import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Pure rules for consuming another machine's exported state.
public enum PeerRules {

    /// How much of the peer's data we are willing to believe right now.
    ///
    /// This is THE load-bearing safety property of the cross-machine feature, and
    /// it exists because HTTP 200 does not mean "live". The peer's dashboard
    /// service reads `state.json` off disk and returns it unconditionally with no
    /// freshness check, and nothing ever deletes that file when the peer's
    /// Visualizer quits. So if the peer's Mac is awake and its Services app is
    /// running but its visualizer has quit or crashed, `/api/state` keeps serving
    /// a perfectly valid, perfectly parseable snapshot of the world as it was
    /// hours or days ago — forever, surviving reboots. Rendering that as live is
    /// the F-053 "pinned forever" disease at machine scale.
    public enum Freshness: String, Sendable, Equatable {
        /// Fetched successfully and the snapshot is still advancing.
        case live
        /// Fetched successfully but the snapshot has stopped advancing — the peer's
        /// visualizer is not running even though its web service still answers.
        case stale
        /// Not fetched successfully for long enough to give up on it.
        case unreachable
    }

    public enum OperationalAvailability: Sendable, Equatable {
        case working
        case available
        case unavailable
    }

    /// The label (a localization key) that replaces this row's plain
    /// "Available" with the tool's own lifecycle, e.g. "Waiting for you" for
    /// a T3 Antigravity thread on an approval and "Completed" once its run
    /// finished (#11). nil keeps the usual label.
    public static func lifecycleLabel(_ session: PeerSession) -> String? {
        guard !session.isDead, operationalAvailability(session) == .available else { return nil }
        return SessionLifecycle.availabilityLabel(status: session.status ?? "available",
                                                  operationalState: session.operationalState,
                                                  lifecycle: session.lifecycle)
    }

    /// Interprets a peer's declared operational state without turning schema drift
    /// into a green "Available" row. Only an absent legacy field may fall back to
    /// the old status vocabulary; an explicit unknown value always fails closed.
    public static func operationalAvailability(_ session: PeerSession) -> OperationalAvailability {
        let declared = session.operationalState?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch declared {
        case "working": return .working
        case "agentsworking", "free": return .available
        case .some(let value) where !value.isEmpty: return .unavailable
        default:
            switch session.status?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() {
            case "working": return .working
            case "idle", "available": return .available
            default: return .unavailable
            }
        }
    }

    /// Whether a peer row has work of its own for Active Tasks: its main
    /// turn or a working agent. The local rule is
    /// `OperationalRules.hasActiveWork` (#42).
    ///
    /// A sender declares `agentsWorking` for a working agent AND for open
    /// background shells or monitors alone (the badge). The second never
    /// counts as work locally, so it must not count here either. The row
    /// tells the two apart when it reports its agents (`children`) and open
    /// background work (`shellCount`/`monitorCount` or live
    /// `backgroundTasks`): no working agent beside that background work
    /// means the declaration is the badge only. A row that reports neither
    /// (an older sender) keeps its declaration as work, as before.
    public static func hasActiveWork(_ session: PeerSession) -> Bool {
        switch operationalAvailability(session) {
        case .unavailable: return false
        case .working: return true
        case .available: break
        }
        guard let children = session.children else { return declaresAgentsWorking(session) }
        if children.contains(where: \.isWorking) { return true }
        return declaresAgentsWorking(session) && openBackgroundTaskCount(session) == 0
    }

    /// Open background shells and monitors the row reports: its counts, or
    /// its live task records when a sender sends only those.
    public static func openBackgroundTaskCount(_ session: PeerSession) -> Int {
        let counted = reportedBackgroundCount(session)
        let listed = (session.backgroundTasks ?? []).filter { $0.process != "exited" }.count
        return max(counted, listed)
    }

    /// The row's shell plus monitor counts, negatives as zero. Saturating:
    /// a count built outside the bounded decoder can never trap (#42 security).
    public static func reportedBackgroundCount(_ session: PeerSession) -> Int {
        let (sum, overflow) = max(0, session.shellCount ?? 0)
            .addingReportingOverflow(max(0, session.monitorCount ?? 0))
        return overflow ? Int.max : sum
    }

    static func declaresAgentsWorking(_ session: PeerSession) -> Bool {
        session.operationalState?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "agentsworking"
    }

    /// Everything the freshness verdict depends on, all measured on the LOCAL
    /// clock. Keeping this a value type keeps the rule pure and testable.
    public struct FreshnessInputs: Sendable, Equatable {
        /// Local time when a fetch last succeeded, nil if never.
        public let lastSuccessAt: Date?
        /// Local time when the peer's `generatedAt` was last observed to CHANGE.
        public let lastAdvanceAt: Date?
        /// Whether the last successful snapshot carried a readable `generatedAt`.
        public let hasTimestamp: Bool

        public init(lastSuccessAt: Date?, lastAdvanceAt: Date?, hasTimestamp: Bool) {
            self.lastSuccessAt = lastSuccessAt
            self.lastAdvanceAt = lastAdvanceAt
            self.hasTimestamp = hasTimestamp
        }
    }

    /// Freshness is derived from whether the peer's snapshot is still ADVANCING,
    /// measured entirely on our own clock — never from an absolute comparison
    /// between their `generatedAt` and our `now`.
    ///
    /// Comparing absolute timestamps looks simpler but is wrong in both
    /// directions: a peer whose clock runs slow reads permanently `stale` even
    /// though it is healthy, and — far worse — a peer whose clock runs fast keeps
    /// a FROZEN snapshot looking `live` forever, defeating the entire safety
    /// property. Change-detection has neither failure: a healthy peer re-exports
    /// every few seconds so `generatedAt` keeps moving, and a dead peer's file is
    /// frozen no matter what its clock says.
    ///
    /// The failure path gets the same tolerance as the staleness path, so one
    /// dropped packet does not collapse the pane to "offline" and snap the shared
    /// quota back to local-only.
    public static func freshness(
        _ inputs: FreshnessInputs,
        now: Date,
        staleAfter: TimeInterval = DomainTiming.Peer.snapshotStaleAfter
    ) -> Freshness {
        guard let lastSuccessAt = inputs.lastSuccessAt else { return .unreachable }
        if now.timeIntervalSince(lastSuccessAt) > staleAfter { return .unreachable }
        // A snapshot with no readable timestamp can never be shown to be advancing,
        // so it can never be trusted as live.
        guard inputs.hasTimestamp, let lastAdvanceAt = inputs.lastAdvanceAt else { return .stale }
        return now.timeIntervalSince(lastAdvanceAt) <= staleAfter ? .live : .stale
    }

    /// True when the peer actually OBSERVED this session, as opposed to merely
    /// having it configured.
    ///
    /// A machine exports a row for every profile it knows about, including ones
    /// whose agent runs on the OTHER Mac. Those come across with
    /// `status`/`operationalState` of `"unknown"` (the exporter's
    /// `hasAuthoritativeOperationalStatus == false` path) and no telemetry
    /// whatsoever — no model, no context, no tokens, no timestamps. Rendering
    /// them produces a full-weight row that says only "Not reported / Starting…",
    /// and on the machine that actually RUNS those agents it duplicates every
    /// live row with an empty twin: one Mac showed its 8 real Hermes rows and
    /// then 8 more claiming to be the other Mac's.
    ///
    /// The rule is symmetric and is exactly what makes the pane useful in the
    /// direction that matters: a Mac that observes no Hermes locally
    /// still sees the other Mac's 8 rows because those carry real state.
    ///
    /// Telemetry is checked as well as the state field so a peer on a build with
    /// a state vocabulary this one does not recognize still renders as long as it
    /// reported something real — schema drift between two hand-installed builds
    /// is the normal case here, and it must degrade a row, not delete it.
    public static func reportsObservedState(_ session: PeerSession) -> Bool {
        if operationalAvailability(session) != .unavailable { return true }
        if session.contextFraction != nil || session.contextUsed != nil { return true }
        if session.tokens?.total != nil || session.costs?.totalUSD != nil { return true }
        if session.activeSeconds != nil || session.timestamps?.lastActiveAt != nil { return true }
        return !(session.model ?? "").isEmpty
    }

    /// Mirror of the local `ClaudeSession.isEngagedHermesProfile` predicate for
    /// remote rows: the owner is mid-something with a profile when it is
    /// working, delegating, or holding real context. Compact mode shows only
    /// engaged Hermes profiles, and that filter must treat the peer's roster
    /// exactly like the local one — otherwise the other Mac's nine idle
    /// profiles pour into the very surface built to hide them.
    ///
    /// `runTimerStart` presence IS the active-work signal (the F-073 export
    /// contract). The agents-only phase, where the declared operational
    /// state reads "agentsWorking", counts through `hasActiveWork`, which
    /// leaves out background shells alone exactly as the local predicate
    /// does (#42).
    public static func isEngagedHermesProfile(_ session: PeerSession) -> Bool {
        if hasActiveWork(session) { return true }
        if session.runTimerStart != nil { return true }
        // Context may be retained as historical telemetry after the source
        // loses operational authority. It is not proof of a live open root.
        guard operationalAvailability(session) != .unavailable else { return false }
        return HermesRosterRules.isEngaged(
            hasActiveWork: false,
            isAlive: !session.isDead,
            contextUsed: session.contextUsed,
            endedAt: session.timestamps?.endedAt
        )
    }

    /// Root rows worth showing, newest activity first. Dead rows are dropped — the
    /// peer already retains them briefly for its own consumers, and another
    /// machine's tombstones are pure noise here. Rows the peer never observed are
    /// dropped for the same reason (see `reportsObservedState`). Duplicate ids are
    /// collapsed because SwiftUI's `ForEach` requires uniqueness and the payload is
    /// remote. The list is capped so a peer sending an absurd number of rows cannot
    /// stall the UI. A tool section gets its own cap (#47). Overview, the
    /// global summary and Blob World keep one combined list per machine.
    public static func visibleSessions(
        _ sessions: [PeerSession],
        provider: SessionProvider? = nil,
        cap: Int = DomainTiming.Peer.displayCap
    ) -> [PeerSession] {
        var seen = Set<String>()
        let unique = sessions.filter { seen.insert($0.id).inserted }
        // Keep the first occurrence of an id across the whole snapshot, then
        // select the tool before sorting and limiting its live rows.
        let rows = provider.map { Self.sessions(unique, provider: $0) } ?? unique
        return ExternalStateRules.liveRows(rows, status: { $0.status })
            .filter(reportsObservedState)
            .sorted { lhs, rhs in
                let l = lhs.timestamps?.lastActiveAt ?? lhs.timestamps?.startedAt ?? .distantPast
                let r = rhs.timestamps?.lastActiveAt ?? rhs.timestamps?.startedAt ?? .distantPast
                if l != r { return l > r }
                return lhs.id < rhs.id
            }
            .prefix(cap)
            .map { $0 }
    }

    /// Issue #11: the rows a provider section LISTS. `visibleSessions` first,
    /// then root rows their own tool reported ended (a stopped T3 Antigravity
    /// thread: status `dead`, lifecycle `ended`, see
    /// `SessionLifecycle.reportsEnded`), newest first, in the room the cap
    /// leaves. They read as Ended, and their `dead` status keeps them out of
    /// every live count. Every other consumer (Overview, counts, Blob World,
    /// notifications, the CLI) keeps reading `visibleSessions`, which still
    /// drops every dead row.
    ///
    /// Issue #24: the cap is a section's, so it applies per tool lane
    /// (`lane(of:)`, the rule `sessions(_:provider:)` filters every section
    /// by): each lane lists at most `cap` rows, and another tool's live rows
    /// never use up a section's room. Lanes come in the order their first
    /// row arrives; a row of a tool this build does not know is left out,
    /// since no section could show it anyway.
    public static func listedSessions(
        _ sessions: [PeerSession],
        cap: Int = DomainTiming.Peer.displayCap
    ) -> [PeerSession] {
        var lanes: [SessionProvider] = []
        var rows: [SessionProvider: [PeerSession]] = [:]
        for session in sessions {
            guard let lane = lane(of: session) else { continue }
            if rows[lane] == nil { lanes.append(lane) }
            rows[lane, default: []].append(session)
        }
        var seen = Set<String>()
        return lanes
            .flatMap { listedSessions(rows[$0] ?? [], laneCap: cap) }
            .filter { seen.insert($0.id).inserted }
    }

    /// One lane's listed rows: live rows first, then ended ones in the room
    /// the cap leaves.
    private static func listedSessions(_ sessions: [PeerSession], laneCap cap: Int) -> [PeerSession] {
        let live = visibleSessions(sessions, cap: cap)
        var seen = Set(live.map(\.id))
        let ended = sessions
            .filter { SessionLifecycle.reportsEnded(status: $0.status, lifecycle: $0.lifecycle?.rawValue) }
            // Never ready or working in a header count, whatever else it says.
            .filter { operationalAvailability($0) == .unavailable }
            .filter { seen.insert($0.id).inserted }
            .sorted { lhs, rhs in
                let l = lhs.timestamps?.endedAt ?? lhs.timestamps?.lastActiveAt ?? .distantPast
                let r = rhs.timestamps?.endedAt ?? rhs.timestamps?.lastActiveAt ?? .distantPast
                if l != r { return l > r }
                return lhs.id < rhs.id
            }
        return live + ended.prefix(max(0, cap - live.count))
    }

    /// Keeps peer rows in the provider lane declared by the exporting machine.
    /// Provider-less rows predate the provider field and remain Claude-compatible;
    /// unknown named providers fail closed instead of being folded into Claude.
    public static func sessions(
        _ sessions: [PeerSession],
        provider: SessionProvider
    ) -> [PeerSession] {
        sessions.filter { session in
            let declared = session.provider?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            switch provider {
            case .claude:
                return declared == nil || declared?.isEmpty == true || declared == SessionProvider.claude.rawValue
            case .codex:
                return declared == SessionProvider.codex.rawValue
            case .hermes:
                return declared == SessionProvider.hermes.rawValue
            case .opencode:
                // Symmetric with the other providers: a peer machine that runs
                // OpenCode publishes these rows, and this Mac must accept them
                // into the opencode lane instead of failing them closed.
                return declared == SessionProvider.opencode.rawValue
            case .antigravity:
                // Issue #11: the Linux collector's T3 Antigravity threads.
                return declared == SessionProvider.antigravity.rawValue
            }
        }
    }

    /// Issue #24: the one lane `sessions(_:provider:)` puts a row in, or nil
    /// for a tool this build does not know (no section shows it): its
    /// declared tool's lane, or Claude's for a row without a provider, as
    /// the switch above accepts it. `LinuxRowCaps24Tests` pins that both
    /// agree.
    static func lane(of session: PeerSession) -> SessionProvider? {
        let declared = session.provider?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let declared, !declared.isEmpty else { return legacyLane }
        return SessionProvider(rawValue: declared)
    }

    /// The lane of a row that predates the provider field (spelled by raw
    /// value: the release privacy scan reads a dotted tool name as a folder).
    private static let legacyLane = SessionProvider(rawValue: "claude")!

    /// Reconstruct a real `RateLimits` from a peer snapshot so the shared-account
    /// quota can go through the SAME merge this app already runs.
    ///
    /// Requires the raw `reportedPercent` (F-074): the display `usagePercent` has
    /// already been through `effectivePercentage(now:)`, which zeroes a stale
    /// window, so merging on it would let a peer's zeroed carryover erase a real
    /// local reading. A peer on an older build sends no raw value, and we return
    /// nil rather than guess — its windows stay displayable, just not mergeable.
    public static func rateLimits(from peer: PeerRateLimits?, now: Date = Date()) -> RateLimits? {
        guard let peer else { return nil }
        let five = window(from: peer.fiveHour, type: .fiveHour, now: now)
        let seven = window(from: peer.weekly, type: .sevenDay, now: now)
        let fable = window(from: peer.fableWeekly, type: .sevenDay, now: now)
        guard five != nil || seven != nil || fable != nil else { return nil }
        return RateLimits(fiveHour: five, sevenDay: seven, fableWeekly: fable)
    }

    private static func window(
        from peer: PeerRateWindow?,
        type: RateLimits.RateWindow.WindowType,
        now: Date
    ) -> RateLimits.RateWindow? {
        guard let peer,
              let resetsAt = peer.resetsAt,
              let observedAt = peer.observedAt,
              let reported = peer.reportedPercent,
              (0...100).contains(reported) else { return nil }
        // Trust the peer's OWN staleness verdict instead of re-deriving one.
        //
        // `canBeStaleImmediatelyAfterReset` is provider-specific — Claude's
        // persisted files can hold pre-reset carryover, while Codex snapshots are
        // live provider data and set it false above 1% — and it is deliberately
        // NOT on the wire. Reconstructing with the init default (`true`) would
        // re-run Claude's heuristic on a Codex window: a peer's freshly-reset
        // Codex weekly reading (nonzero percent, a nearly-full window remaining)
        // exceeds the 6d20h threshold and would be silently zeroed, erasing
        // exactly the quota this feature exists to surface. The peer already made
        // that call correctly with its own flag and clock for short windows.
        // Weekly ignores age/withheld flags; `effectivePercentage` zeroes a window
        // whose `resetsAt` has passed, which is pure clock arithmetic and safe.
        guard peer.isStale != nil, type == .sevenDay || peer.isStale == false else { return nil }
        let shortValidity = min(resetsAt, peer.validUntil ?? observedAt.addingTimeInterval(DomainTiming.Peer.quotaObservationStaleAfter))
        guard observedAt <= now,
              type == .sevenDay || shortValidity > now else { return nil }
        // Sanity-bound the window against its own type. The two machines run
        // drifting hand-installed builds and CLI versions, and a mislabelled or
        // corrupted window (a 7-day reset arriving under the `fiveHour` key) would
        // otherwise win every `RateLimits.merged` comparison on `resetsAt` and pin
        // the shared quota permanently.
        //
        let horizon = resetsAt.timeIntervalSince(observedAt)
        guard horizon > 0, horizon <= maxHorizon(for: type) else { return nil }
        return RateLimits.RateWindow(
            usedPercentage: reported,
            resetsAt: resetsAt,
            windowType: type,
            canBeStaleImmediatelyAfterReset: false,
            observedAt: observedAt,
            maximumObservationAge: shortValidity.timeIntervalSince(observedAt)
        )
    }

    private static func maxHorizon(for type: RateLimits.RateWindow.WindowType) -> TimeInterval {
        switch type {
        case .fiveHour: return 5 * 60 * 60 + 30 * 60
        case .sevenDay: return 7 * 24 * 60 * 60 + 60 * 60
        }
    }

    /// Reconciles two observations only after both sides prove the same account.
    /// A configured peer is not identity proof: missing or unequal fingerprints
    /// leave the local quota untouched.
    public static func accountMatches(
        localFingerprint: String?,
        peer: PeerRateLimits?
    ) -> Bool {
        guard let local = localFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty,
              let remote = peer?.weeklyAccountFingerprint?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !remote.isEmpty else { return false }
        return NetworkStateProjection.accountPseudonym(local) == NetworkStateProjection.accountPseudonym(remote)
    }

    /// Two subscriptions require two different identities for the same provider.
    public static func accountsDiffer(
        localFingerprint: String?,
        peer: PeerRateLimits?
    ) -> Bool {
        guard let local = localFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty,
              let remote = peer?.weeklyAccountFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !remote.isEmpty else { return false }
        return !accountMatches(localFingerprint: local, peer: peer)
    }

    /// The plain-English line Diagnostics shows for `accountsDiffer`.
    public static func differentAccountNote(peer: String, provider: String) -> String {
        "\(peer) is signed in to a different \(provider) account, so its limits are not shown here"
    }

    /// True when this Mac can neither corroborate nor contradict the peer's
    /// account: it has no provider identity of its own AND no quota observations
    /// of its own. With zero local evidence there is nothing to reconcile and
    /// nothing a wrong-account peer window could corrupt, so the live peer's
    /// windows may be SHOWN instead of nothing (s113: check the Codex quota
    /// from one Mac without waking the other). The moment this Mac
    /// gains either an identity or a local observation, the strict
    /// fingerprint-proved merge is back in charge — a mismatched or unproven
    /// account can never override real local data.
    public static func mayAdoptPeerQuota(
        localFingerprint: String?,
        local: RateLimits?
    ) -> Bool {
        let identity = localFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard identity.isEmpty else { return false }
        return local?.fiveHour == nil && local?.sevenDay == nil && local?.fableWeekly == nil
    }

    /// Normalize the identity evidence before assigning anonymous readings.
    /// An anonymous reading can follow a single known account, or a provider
    /// with no known identities. It cannot choose between proven accounts.
    public static func quotaAccount(_ fingerprint: String?) -> String? {
        guard let value = fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return NetworkStateProjection.accountPseudonym(value)
    }

    public static func quotaAccount(_ fingerprint: String?, among known: Set<String>) -> String? {
        quotaAccount(fingerprint) ?? (known.count == 1 ? known.first : nil)
    }

    /// Merge the primary and linked-machine readings for each distinct
    /// account. Keep only proven groups when the provider has several accounts.
    public static func quotaGroups(local: RateLimits?, fingerprint: String?,
                                   linked: [(label: String, limits: PeerRateLimits)], now: Date = Date())
        -> (limits: RateLimits?, peerOnly: RateLimits?, peerLabel: String?, others: [(label: String, limits: RateLimits)]) {
        let linked = linked.filter { !$0.limits.isDashboardObservation }
        let localProof = quotaAccount(fingerprint)
        let proofs = Set(linked.compactMap { quotaAccount($0.limits.weeklyAccountFingerprint) }
            + [localProof].compactMap { $0 })
        let anonymous = ""
        let home = quotaAccount(fingerprint, among: proofs) ?? anonymous
        var groups: [String: RateLimits] = [:]
        if let local, localProof != nil || proofs.count < 2 { groups[home] = local }
        var labels: [String: String] = [:]
        var order: [String] = []
        for reader in linked {
            let proof = quotaAccount(reader.limits.weeklyAccountFingerprint, among: proofs)
            guard proof != nil || proofs.count < 2,
                  let limits = rateLimits(from: reader.limits, now: now) else { continue }
            let account = proof ?? anonymous
            if labels[account] == nil {
                labels[account] = reader.label
                order.append(account)
            }
            groups[account] = RateLimits.merged(groups[account], limits, now: now)
        }
        // With no local account evidence, use the first proven account as the
        // primary block and show the remaining proven accounts separately.
        let primary = groups[home] == nil && localProof == nil ? order.first ?? home : home
        let limits = groups[primary]
        let peerOnly = localProof == nil && (local == nil || proofs.count > 1) ? limits : nil
        let others = order.filter { $0 != primary }.compactMap { account -> (String, RateLimits)? in
            guard let label = labels[account], let limits = groups[account] else { return nil }
            return (label, limits)
        }
        return (limits, peerOnly, peerOnly == nil ? nil : labels[primary], others)
    }

    /// Display-only provenance follows the same selection as the percentages.
    /// `peerRateLimits` contains ONLY the windows actually won by a usable peer;
    /// it is not another export and must never be re-published as local evidence.
    public struct SharedQuotaSelection: Sendable {
        public let rateLimits: RateLimits?
        public let peerRateLimits: RateLimits?
        /// #115: the windows that may carry a machine badge. A subscription
        /// limit belongs to the account, not to a machine, so a peer reading
        /// of the SAME proven account is one account value: it wins on age
        /// like any reading but is nil here, whichever Mac polled last. Only
        /// a reading of an account this Mac does not have (the no-local-
        /// evidence adoption) is the other machine's account and keeps it.
        public let peerAccountRateLimits: RateLimits?

        init(rateLimits: RateLimits?, peerRateLimits: RateLimits?, peerAccountRateLimits: RateLimits? = nil) {
            self.rateLimits = rateLimits
            self.peerRateLimits = peerRateLimits
            self.peerAccountRateLimits = peerAccountRateLimits
        }
    }

    /// #115: a limit read from an account this Mac does not have is named as
    /// that machine's ACCOUNT ("MacBook's account"), never as the machine
    /// alone, which reads as sessions that ran there.
    public static func peerAccountLabel(_ machineLabel: String) -> String {
        VisualizerLocalization.format("%@'s account", machineLabel)
    }

    public static func sharedQuotaSelection(
        local: RateLimits?,
        localAccountFingerprint: String?,
        peer: PeerRateLimits?,
        peerFreshness: Freshness,
        now: Date = Date()
    ) -> SharedQuotaSelection {
        guard peer?.isDashboardObservation != true, var remote = rateLimits(from: peer, now: now) else {
            return SharedQuotaSelection(rateLimits: local, peerRateLimits: nil)
        }
        if peerFreshness != .live {
            guard !mayAdoptPeerQuota(localFingerprint: localAccountFingerprint, local: local) else {
                return SharedQuotaSelection(rateLimits: local, peerRateLimits: nil)
            }
            remote.fiveHour = nil
        }
        guard remote.fiveHour != nil || remote.sevenDay != nil || remote.fableWeekly != nil else {
            return SharedQuotaSelection(rateLimits: local, peerRateLimits: nil)
        }
        if !accountsDiffer(localFingerprint: localAccountFingerprint, peer: peer) {
            let fiveHour = RateLimits.preferredWindow(local?.fiveHour, remote.fiveHour, now: now)
            let weekly = RateLimits.preferredWindow(local?.sevenDay, remote.sevenDay, now: now)
            let fable = RateLimits.preferredWindow(local?.fableWeekly, remote.fableWeekly, now: now)
            let fromPeer = RateLimits(
                fiveHour: fiveHour.winner == .second ? fiveHour.window : nil,
                sevenDay: weekly.winner == .second ? weekly.window : nil,
                fableWeekly: fable.winner == .second ? fable.window : nil)
            let hasPeer = fromPeer.fiveHour != nil || fromPeer.sevenDay != nil || fromPeer.fableWeekly != nil
            // One account read by two Macs: the newest reading wins, with no
            // machine badge (#115). Nothing is hidden or aged out here.
            return SharedQuotaSelection(
                rateLimits: RateLimits(fiveHour: fiveHour.window, sevenDay: weekly.window, fableWeekly: fable.window),
                peerRateLimits: hasPeer ? fromPeer : nil,
                peerAccountRateLimits: hasPeer && mayAdoptPeerQuota(localFingerprint: localAccountFingerprint, local: local) ? fromPeer : nil)
        }
        return SharedQuotaSelection(rateLimits: local, peerRateLimits: nil)
    }

    public static func sharedRateLimits(
        local: RateLimits?,
        localAccountFingerprint: String?,
        peer: PeerRateLimits?,
        peerFreshness: Freshness,
        now: Date = Date()
    ) -> RateLimits? {
        sharedQuotaSelection(local: local, localAccountFingerprint: localAccountFingerprint,
            peer: peer, peerFreshness: peerFreshness, now: now).rateLimits
    }

    /// Normalized health band for a peer row.
    ///
    /// The peer ships `HealthPhase`'s rawValue, which is CAPITALIZED
    /// ("Fresh"/"Warm"/"Heavy"/"Critical"). Matching it lowercase silently falls
    /// through for every row, so normalization lives here rather than in a view.
    /// Returning nil means "unknown band" — the caller should fall back rather
    /// than invent a color.
    public static func healthBand(_ phase: String?) -> String? {
        switch phase?.lowercased() {
        case "fresh": return "fresh"
        case "warm": return "warm"
        case "heavy": return "heavy"
        case "critical": return "critical"
        default: return nil
        }
    }

    // MARK: - Peer address

    /// A configured LAN address wins when both routes are present. Each route is
    /// independently validated as a literal IP; no DNS resolution or redirects.
    public static func addressCandidates(lan: String, tailscale: String) -> [String] {
        [(lan, DashboardNetworkScope.lan), (tailscale, .tailscale)].compactMap { address, scope in
            guard let url = stateURL(forPeerAddress: address),
                  let host = url.host,
                  DashboardNetworkScope.classify(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) == scope else { return nil }
            return address
        }
    }

    /// Port Visualizer itself serves `/api/state` on (s113). App-owned, distinct
    /// from the legacy dashboard port so the two listeners never fight over a
    /// bind when both run on one Mac.
    public static let appStatePort = 8078
    /// Port of the externally-run Python dashboard service — the pre-s113 way a
    /// Mac shared its state, kept as a poll fallback so a peer that has not
    /// updated (or runs only the Services-Hub dashboard) keeps working.
    public static let legacyDashboardPort = 8077

    /// Ports to try for a peer address, in preference order. An explicit
    /// `host:port` pins that single port; a bare host tries the app's own
    /// listener first, then the legacy dashboard service. Empty when the
    /// address is not a valid peer address at all.
    public static func portCandidates(forPeerAddress raw: String) -> [Int] {
        guard stateURL(forPeerAddress: raw) != nil else { return [] }
        if let pinned = explicitPort(forPeerAddress: raw) { return [pinned] }
        return [appStatePort, legacyDashboardPort]
    }

    /// The port the user explicitly typed, if any — parsed with the same
    /// components-based parse as `stateURL`, never a hand-split on ":".
    private static func explicitPort(forPeerAddress raw: String) -> Int? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let lowered = text.lowercased()
        if lowered.contains("://") && !lowered.hasPrefix("http://") { return nil }
        let candidate = lowered.hasPrefix("http://") ? text : "http://\(text)"
        return URLComponents(string: candidate)?.port
    }

    /// Normalize a user-entered peer address into a state URL.
    ///
    /// Accepts a bare host or IP (`peer-mac`, `100.64.0.42`), an
    /// optional `host:port`, a bracketed IPv6 literal, or a full `http://` URL.
    ///
    /// Validation runs against the PARSED components, never a hand-split
    /// substring. Splitting the raw text and then rebuilding the URL by string
    /// interpolation creates a parser differential: `100.64.0.1@evil.com` splits
    /// to an "allowed" host under naive rules, but Foundation and CFNetwork read
    /// the part before `@` as userinfo and connect to `evil.com`. Rejecting any
    /// URL that carries userinfo, and allowlisting `components.host` after
    /// percent-decoding, closes that gap.
    public static func stateURL(forPeerAddress raw: String, defaultPort: Int = 8077) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        // The peer service is plain HTTP on the tailnet; any other scheme is a
        // sign the address was pasted from somewhere it should not have been.
        let lowered = text.lowercased()
        if lowered.contains("://") && !lowered.hasPrefix("http://") { return nil }

        let candidate = lowered.hasPrefix("http://") ? text : "http://\(text)"
        guard let components = URLComponents(string: candidate) else { return nil }
        guard components.user == nil, components.password == nil else { return nil }
        guard components.query == nil, components.fragment == nil else { return nil }
        let path = components.path
        guard path.isEmpty || path == "/" else { return nil }
        guard let host = components.host?.removingPercentEncoding, !host.isEmpty else { return nil }
        guard ipv4Octets(host) != nil || host.contains(":"),
              isAllowedPeerHost(host) else { return nil }

        let port = components.port ?? defaultPort
        guard port > 0, port <= 65_535 else { return nil }

        var out = URLComponents()
        out.scheme = "http"
        out.host = host
        out.port = port
        out.path = "/api/state"
        return out.url
    }

    /// The other Mac's shared-usage document (s128, F-121). Only Visualizer's
    /// own listener serves it, so a bare address — or one pinned to the legacy
    /// dashboard port — dials `appStatePort`; any other explicit port is kept.
    public static func usageFactsURL(forPeerAddress raw: String) -> URL? {
        guard let state = stateURL(forPeerAddress: raw, defaultPort: appStatePort),
              var components = URLComponents(url: state, resolvingAgainstBaseURL: false) else { return nil }
        if components.port == legacyDashboardPort { components.port = appStatePort }
        components.path = PeerUsageExchange.route
        return components.url
    }

    /// The browser dashboard is a separate service on the paired Mac. Reuse
    /// the validated peer IP, but always dial its dashboard port: an explicit
    /// :8078 pairing address names Visualizer's state listener, not the page.
    public static func dashboardURL(forPeerAddress raw: String) -> URL? {
        guard let state = stateURL(forPeerAddress: raw),
              var components = URLComponents(url: state, resolvingAgainstBaseURL: false) else { return nil }
        components.port = legacyDashboardPort
        components.path = "/"
        return components.url
    }

    public static func dashboardOpenURL(
        localURL: URL,
        localReachable: Bool,
        peerEnabled: Bool,
        peerAddress: String
    ) -> URL {
        if localReachable { return localURL }
        if peerEnabled, let remote = dashboardURL(forPeerAddress: peerAddress) { return remote }
        return localURL
    }

    /// Hosts this client is willing to poll every few seconds.
    ///
    /// Only canonical IP literals are accepted so the destination validated here
    /// is exactly what URLSession connects to. Hostnames would require a custom
    /// resolver plus address pinning to resist DNS rebinding and search-domain
    /// expansion. Allowed ranges: loopback, RFC1918 IPv4, IPv6 ULA and
    /// Tailscale. LAN transport is unencrypted and must be explicitly enabled
    /// on the serving peer; an optional token restricts reads, not interception.
    /// Canonical IP literals only; DashboardNetworkScope supplies the range map.
    public static func isAllowedPeerHost(_ host: String) -> Bool {
        var lower = host.lowercased()
        if lower.hasPrefix("[") && lower.hasSuffix("]") {
            lower = String(lower.dropFirst().dropLast())
        }
        guard !lower.isEmpty else { return false }
        if lower.contains(":") { return DashboardNetworkScope.classify(lower) != nil }
        guard ipv4Octets(lower) != nil else { return false }
        return DashboardNetworkScope.classify(lower) != nil
    }

    /// Host part of a user-entered peer address, for UI labels. Goes through the
    /// same parse as `stateURL` — a hand-split on ":" renders a bracketed IPv6
    /// literal as "[fd7a" (s101 re-audit). Nil when the address is not valid.
    public static func displayHost(forPeerAddress raw: String) -> String? {
        stateURL(forPeerAddress: raw)?.host
    }

    /// Strict dotted-quad parse. Rejects leading zeros and any non-decimal form so
    /// alternate IP encodings cannot reach the range checks.
    private static func ipv4Octets(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber) else { return nil }
            if part.count > 1 && part.hasPrefix("0") { return nil }
            guard let value = Int(part), (0...255).contains(value) else { return nil }
            out.append(value)
        }
        return out
    }

}
