import Foundation

/// Pure rules for the external dashboard state contract.
public enum ExternalStateRules {
    public struct Counts: Equatable, Sendable {
        public let total: Int
        public let active: Int
        public let available: Int
        public let dead: Int

        public init(total: Int, active: Int, available: Int, dead: Int) {
            self.total = total
            self.active = active
            self.available = available
            self.dead = dead
        }
    }

    /// Counts represent currently usable/live workloads. Dead history never
    /// contributes to live totals, including the legacy `dead` count field.
    public static func counts(for statuses: [String]) -> Counts {
        let active = statuses.filter { $0 == "working" }.count
        let available = statuses.filter { $0 == "available" }.count
        return Counts(total: active + available, active: active, available: available, dead: 0)
    }

    /// The same live roster gate for local publication and received peer rows.
    /// Unknown/offline roster placeholders remain honest rows, not dead history.
    public static func liveRows<Row>(_ rows: [Row], status: (Row) -> String?) -> [Row] {
        rows.filter { status($0) != "dead" }
    }

    public static func rosterStatus(isAlive: Bool, isPlaceholder: Bool = false,
                                    isAuthoritative: Bool, isWorking: Bool) -> String {
        if isPlaceholder && !isAlive { return "unknown" }
        guard isAuthoritative else { return "unknown" }
        return isAlive ? (isWorking ? "working" : "available") : "dead"
    }

    /// User-visible activity follows real timestamped transcript entries. Raw
    /// JSONL mtimes also move for untimestamped metadata rewrites.
    public static func lastActiveAt(lastEntryDate: Date?, startedAt: Date) -> Date {
        lastEntryDate ?? startedAt
    }

    /// The two per-row export gates, derived together so the exporter cannot
    /// re-derive one independently and drift from the other.
    public static func operationalState(rosterStatus: String, activeChildAgentCount: Int, backgroundTaskCount: Int = 0) -> String {
        switch rosterStatus {
        case "working": return "working"
        case "available": return activeChildAgentCount > 0 || backgroundTaskCount > 0 ? "agentsWorking" : "free"
        case "dead": return "dead"
        default: return "unknown"
        }
    }

    public static func availabilityLabel(status: String, operationalState: String, activeAgents: Int) -> String {
        if status == "working" && operationalState == "working" { return "Working" }
        if status == "dead" { return "Ended" }
        guard status == "available" else { return "Status unknown" }
        if operationalState == "agentsWorking", activeAgents > 0 {
            return "Available · \(activeAgents) agent\(activeAgents == 1 ? "" : "s") working"
        }
        return "Available"
    }

    public struct SessionGates: Equatable {
        /// `"working"` / `"available"` / `"dead"` — the main-turn status string.
        public let status: String
        /// Whether this row exports `currentTaskSeconds` + `currentTaskStartedAt`.
        public let exportsRunTimer: Bool

        public init(status: String, exportsRunTimer: Bool) {
            self.status = status
            self.exportsRunTimer = exportsRunTimer
        }
    }

    /// Root status and its run timer both follow the root's own main turn.
    /// A delegating idle root is available; its children keep their own timers.
    public static func sessionGates(
        isAlive: Bool,
        currentTaskIsActive: Bool,
        hasActiveWork: Bool
    ) -> SessionGates {
        let status: String
        if !isAlive {
            status = "dead"
        } else {
            status = currentTaskIsActive ? "working" : "available"
        }
        return SessionGates(
            status: status,
            exportsRunTimer: status == "working"
        )
    }

    /// The full per-row export gate set (F-097 item 2). `exportSession` fans
    /// ~20 fields out across these booleans; deriving them TOGETHER in one
    /// Core call keeps any two gates from being re-derived independently and
    /// drifting (the same discipline `sessionGates` already enforces for the
    /// status/run-timer pair, which this composes).
    public struct SessionFieldPolicy: Equatable {
        /// `sessionGates.status`, overridden to `"unknown"` when the row has
        /// no authoritative operational status (an unobserved Hermes profile).
        public let status: String
        public let exportsRunTimer: Bool
        /// Totals/cost/tool telemetry. Hermes rows suppress it until the
        /// profile read is authoritative; other providers always export.
        public let exportsUsageTelemetry: Bool
        /// Weekly telemetry — the SAME rule as usage telemetry today, kept as
        /// its own gate because the two cover different consumer surfaces and
        /// must be able to diverge without a schema audit.
        public let exportsWeeklyTelemetry: Bool
        public let exportsTimeline: Bool
        /// Goal/shell/monitor/accomplished — signals that die with the row.
        public let exportsLiveOnlySignals: Bool
        /// Deliberately keyed to the main-turn `"working"` status, not
        /// `hasActiveWork` (F-073: active tools are main-turn tools).
        public let exportsActiveTools: Bool
        /// Health bands need a live row AND a real usage reading.
        public let exportsHealth: Bool

        public init(
            status: String,
            exportsRunTimer: Bool,
            exportsUsageTelemetry: Bool,
            exportsWeeklyTelemetry: Bool,
            exportsTimeline: Bool,
            exportsLiveOnlySignals: Bool,
            exportsActiveTools: Bool,
            exportsHealth: Bool
        ) {
            self.status = status
            self.exportsRunTimer = exportsRunTimer
            self.exportsUsageTelemetry = exportsUsageTelemetry
            self.exportsWeeklyTelemetry = exportsWeeklyTelemetry
            self.exportsTimeline = exportsTimeline
            self.exportsLiveOnlySignals = exportsLiveOnlySignals
            self.exportsActiveTools = exportsActiveTools
            self.exportsHealth = exportsHealth
        }
    }

    public static func sessionFieldPolicy(
        isAlive: Bool,
        currentTaskIsActive: Bool,
        hasActiveWork: Bool,
        isHermes: Bool,
        hasAuthoritativeOperationalStatus: Bool,
        hasAuthoritativeUsageTelemetry: Bool,
        hasAuthoritativeWeeklyTelemetry: Bool = true,
        hasAuthoritativeTimeline: Bool,
        hasUsage: Bool
    ) -> SessionFieldPolicy {
        let gates = sessionGates(
            isAlive: isAlive,
            currentTaskIsActive: currentTaskIsActive,
            hasActiveWork: hasActiveWork
        )
        let status = hasAuthoritativeOperationalStatus ? gates.status : "unknown"
        let usageTelemetry = !isHermes || hasAuthoritativeUsageTelemetry
        return SessionFieldPolicy(
            status: status,
            exportsRunTimer: gates.exportsRunTimer && hasAuthoritativeOperationalStatus,
            exportsUsageTelemetry: usageTelemetry,
            // The two gates have now actually diverged, which is why the weekly
            // one was kept separate: a provider can hold authoritative LIFETIME
            // counters while its WEEK cannot be computed. OpenCode is exactly
            // that case — the session table is its lifetime rollup, but the
            // week has to be summed from `message` rows, and an unreadable
            // message window must publish `nil` (unavailable) rather than the
            // zero it would otherwise be forced to show.
            exportsWeeklyTelemetry: usageTelemetry && hasAuthoritativeWeeklyTelemetry,
            exportsTimeline: hasAuthoritativeTimeline,
            exportsLiveOnlySignals: isAlive,
            exportsActiveTools: status == "working",
            exportsHealth: isAlive && hasUsage
        )
    }

    /// A provider-level `weekly` entry as it is published.
    ///
    /// `tokens`/`costUSD` are `nil` when the week is only a LOWER BOUND, so no
    /// consumer can read an unreadable week as "this week was exactly none".
    public struct WeeklyPublication: Equatable {
        public let tokens: Int?
        public let costUSD: Double?
        public let activeSeconds: Double

        public init(tokens: Int?, costUSD: Double?, activeSeconds: Double) {
            self.tokens = tokens
            self.costUSD = costUSD
            self.activeSeconds = activeSeconds
        }
    }

    /// The published form of a PROVIDER-LEVEL weekly aggregate.
    ///
    /// The per-session lane already refuses to publish an unread week: when
    /// `hasAuthoritativeWeeklyTelemetry` is false, `sessionFieldPolicy` clears
    /// `exportsWeeklyTelemetry` and the exporter writes `tokens.weekly` /
    /// `costs.weeklyUSD` as `nil`. The provider-level aggregate had no
    /// equivalent gate, so the SAME unavailable week reappeared as a confident
    /// `0` in `state.json`'s `weekly` dict — a lower bound presented as a
    /// measurement. This is that gate, promoted to the aggregate: the week is
    /// exact only when EVERY session contributing to it was exact.
    ///
    /// `activeSeconds` is deliberately NOT gated. The per-session field this
    /// mirrors is carried by the TIMELINE gate, not the weekly one, and an
    /// unavailable weekly read carries no active-time figure to suppress.
    ///
    /// An EMPTY contributor list is exact: nothing was observed, and reaching a
    /// store to find nothing in it is an answer rather than a failure — the
    /// same distinction `WeekSplit` draws between an empty week window and an
    /// unreadable one. It is also what keeps the three lanes that predate the
    /// flag publishing exactly what they published before.
    ///
    /// An accumulator-shaped lane can only use this while its contributors are
    /// the published rows: a total folded in from sessions that have since left
    /// the roster has no per-row flag here, so such a lane must either keep its
    /// closed portion empty or widen this gate to cover it. Do not fold closed
    /// totals into an aggregate published through this call without doing so.
    public static func weeklyPublication(
        tokens: Int,
        costUSD: Double,
        activeSeconds: Double,
        contributorWeeksAreExact: [Bool] = []
    ) -> WeeklyPublication {
        let isExact = !contributorWeeksAreExact.contains(false)
        return WeeklyPublication(
            tokens: isExact ? tokens : nil,
            costUSD: isExact ? costUSD : nil,
            activeSeconds: activeSeconds
        )
    }

    /// PUBLISH-SIDE AGGREGATE CLAMP (repo-wide policy touch).
    ///
    /// `PeerState.decode` rejects a snapshot ABOVE
    /// `DomainTiming.Peer.maxDecodedSessions` (64) as a whole — one extra row
    /// and the other Mac loses every provider's rows and the shared quota with
    /// them. The local exporter otherwise publishes whatever the four lanes
    /// produced, so that bound was reachable purely by having a busy machine.
    ///
    /// Live rows are kept in their snapshot order. The budget sits
    /// well above any roster observed in practice, so this trims nothing in
    /// normal operation; it exists to make the whole-snapshot reject
    /// unreachable by construction rather than merely unlikely.
    public static func clampedRoster<Element>(
        live: [Element],
        budget: Int = DomainTiming.Peer.publishedSessionBudget
    ) -> [Element] {
        guard budget > 0 else { return [] }
        let liveCount = min(live.count, budget)
        return Array(live.prefix(liveCount))
    }

    /// One export pass's roster, split into the two answers it has to give.
    ///
    /// They are deliberately NOT the same set, and giving them in one value is
    /// what keeps a caller from re-deriving either of them:
    ///
    /// - `sessions` is what goes ON THE WIRE, clamped to the peer budget above.
    /// - `counted` is what `counts` / `providerCounts` DESCRIBE — the whole
    ///   roster the machine actually has, before the clamp.
    ///
    /// Deriving the counts from the clamped rows instead (the defect this
    /// exists to prevent) makes a busy machine under-report every provider, and
    /// because the browser dashboard's provider roster unions session rows with
    /// `providerCounts` (F-098), a provider whose rows were trimmed would then
    /// disappear from the peer's dashboard entirely while still being active
    /// here. The clamp is a transport concern; the counts are a statement about
    /// the machine, so only the transport half may be trimmed.
    public struct RosterPublication<Element> {
        /// Rows that go on the wire (`ExportState.sessions`).
        public let sessions: [Element]
        /// Rows the counts describe (`ExportState.counts` /
        /// `ExportState.providerCounts`) — pre-clamp live rows only.
        public let counted: [Element]

        public init(sessions: [Element], counted: [Element]) {
            self.sessions = sessions
            self.counted = counted
        }
    }

    /// Publish only live roots, with full pre-cap accounting.
    public static func rosterForPublication<Element>(
        live: [Element],
        budget: Int = DomainTiming.Peer.publishedSessionBudget
    ) -> RosterPublication<Element> {
        RosterPublication(
            sessions: clampedRoster(live: live, budget: budget),
            counted: live
        )
    }

    /// Issue #11: live roots as above, then roots their own tool reported
    /// ended (`SessionLifecycle.reportsEnded`, given newest first), so the
    /// other machine can list them as Ended. Ended rows only take the budget
    /// the live rows leave, at most `DomainTiming.Peer.displayCap` of them,
    /// and they are never `counted`: totals stay the live rows' totals.
    public static func rosterForPublication<Element>(
        live: [Element],
        reportedEnded: [Element],
        budget: Int = DomainTiming.Peer.publishedSessionBudget
    ) -> RosterPublication<Element> {
        let sessions = clampedRoster(live: live, budget: budget)
        let room = min(max(0, budget - sessions.count), DomainTiming.Peer.displayCap)
        return RosterPublication(
            sessions: sessions + reportedEnded.prefix(room),
            counted: live
        )
    }

    /// Child export status: regular file-based children export only
    /// `"working"` or `"dead"`; live idle process/worktree-style children may
    /// export `"available"`. Completed children remain history, not root rows.
    public static func childStatus(
        isActive: Bool,
        didComplete: Bool,
        subagentType: String
    ) -> String {
        if isActive { return "working" }
        let mayIdle = subagentType == "process"
            || subagentType == "worktree"
            || subagentType == "codex-session"
            || subagentType == OpenCodeSessionRules.subagentType
        if mayIdle, !didComplete { return "available" }
        return "dead"
    }
}
