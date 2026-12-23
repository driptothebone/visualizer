import Foundation

/// One process observed in a `ps` listing, reduced to the two fields that carry
/// authority: the kernel-reported pid and the kernel-reported executable path.
/// Free-form command text is deliberately absent — a shell command line that
/// merely mentions `opencode` is not evidence that OpenCode is running.
public struct OpenCodeProcessObservation: Equatable, Sendable {
    public let pid: Int
    public let executablePath: String

    public init(pid: Int, executablePath: String) {
        self.pid = pid
        self.executablePath = executablePath
    }
}

/// Parses the output of `ps -x -o pid=,comm=`.
///
/// `comm` is the kernel's own view of the executable, not the argv the process
/// chose for itself, which is what makes it authority. Fails CLOSED — an
/// unparseable line means the listing's shape changed, and silently treating a
/// shape change as "nothing is running" would mark every row dead.
public enum OpenCodeProcessList {
    public static func parse(_ output: String, maximumCount: Int) -> [OpenCodeProcessObservation]? {
        guard maximumCount > 0 else { return nil }
        var observations: [OpenCodeProcessObservation] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let separator = line.firstIndex(where: { $0.isWhitespace }) else { return nil }
            guard let pid = Int(line[line.startIndex..<separator]), pid > 0, pid <= Int(Int32.max) else {
                return nil
            }
            let path = line[separator...].trimmingCharacters(in: .whitespaces)
            observations.append(OpenCodeProcessObservation(pid: pid, executablePath: path))
            if observations.count > maximumCount { return nil }
        }
        return observations
    }
}

/// Pure mapping and aggregation rules for OpenCode's SQLite session rows.
///
/// Kept beside `HermesSessionRules` and `CodexTokenCountReducer` in the shared
/// core so the regression runner can exercise the mapping the app publishes —
/// the reader owns the IO, these own the meaning.
public enum OpenCodeSessionRules {

    /// `SubagentInfo.subagentType` for an OpenCode child session. Registered in
    /// `ExternalStateRules.childStatus`' idle-capable list, so a durable child
    /// session that is not running right now still exports `available` rather
    /// than `dead`.
    public static let subagentType = "opencode-session"

    /// OpenCode stamps `time_*` columns in epoch MILLISECONDS (`Date.now()`),
    /// but a future version could store seconds. The two ranges are six orders
    /// of magnitude apart, so a magnitude test identifies the unit without
    /// guessing: 1e11 is year 5138 as seconds and 1973 as milliseconds.
    public static func date(fromDatabaseInteger value: Int64) -> Date? {
        guard value > 0 else { return nil }
        let seconds = value >= 100_000_000_000 ? Double(value) / 1_000 : Double(value)
        // Reject implausible stamps (pre-2001 or far future) instead of
        // publishing a 1970 row or a year-50_000 timer.
        guard seconds >= 1_000_000_000, seconds <= 4_102_444_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// The database stamp a `Date` maps back to, for the message-window query.
    /// The inverse of `date(fromDatabaseInteger:)` in the millisecond unit
    /// OpenCode 1.18.x writes.
    public static func databaseInteger(from date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    /// Canonical token total over the counters `opencode stats` reports.
    ///
    /// Reasoning is deliberately NOT added: opencode reports it as its own
    /// column beside output, and summing it would double-count on any version
    /// that folds reasoning into `tokens_output`. Implausible or overflowing
    /// counters return nil so the caller can drop the row rather than publish a
    /// fabricated total. The weekly split uses this SAME vocabulary, so a
    /// session's weekly number can never be computed over a different counter
    /// set than its lifetime number.
    public static func canonicalTokenTotal(
        input: Int,
        output: Int,
        cacheRead: Int,
        cacheWrite: Int
    ) -> Int? {
        let counters = [input, output, cacheRead, cacheWrite]
        let maximumPersistedTokenTotal = 1_000_000_000_000
        guard counters.allSatisfy({ (0...maximumPersistedTokenTotal).contains($0) }) else {
            return nil
        }
        var total = 0
        for counter in counters {
            let (next, overflow) = total.addingReportingOverflow(counter)
            guard !overflow, next <= maximumPersistedTokenTotal else { return nil }
            total = next
        }
        return total
    }

    /// Row label: OpenCode's session title when it has one, else the working
    /// folder's name (`SessionFolderName`, the same fallback Claude rows use).
    /// The name OpenCode gives a session before it has a title ("New session
    /// - <time>") is a date, not a title (#206).
    public static func displayName(title: String, directory: String) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty,
           trimmedTitle.range(of: #"^(New|Child) session - \d{4}-\d{2}-\d{2}T[0-9:.]+Z$"#, options: .regularExpression) == nil {
            return trimmedTitle
        }
        return SessionFolderName.label(forWorkingDirectory: directory) ?? SessionFolderName.generic(provider: "opencode")
    }

    /// The model identity OpenCode stores, normalized to `provider/model`, or
    /// nil when the stored value cannot be decoded into one.
    ///
    /// 1.18.30 writes `session.model` as a JSON OBJECT — `{ id, providerID,
    /// variant }` — not the slash-delimited string the older storage layout
    /// used, so a slash-only reader lost the provider half entirely. Both
    /// shapes are understood, and BOTH must yield a complete identity:
    ///
    /// - a structured value needs a non-empty `providerID` AND a non-empty `id`;
    /// - a value that does not claim to be structured (`{ … }`) is the legacy
    ///   `provider/model` string and must still carry a non-empty provider and a
    ///   non-empty model around its first slash;
    /// - anything else — a bare model name, an empty half, malformed JSON —
    ///   yields nil. Half an identity is not an identity, and returning the raw
    ///   bytes would publish a fake model with no provider at every display
    ///   site that trusts `Row.model`'s contract.
    public static func modelIdentity(fromStoredValue stored: String?) -> String? {
        guard let stored else { return nil }
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.hasPrefix("{") else { return legacyModelIdentity(trimmed) }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let provider = nonEmptyComponent(object["providerID"]),
              let model = nonEmptyComponent(object["id"]) else { return nil }
        return "\(provider)/\(model)"
    }

    /// The historical `provider/model` string, canonicalized: exactly one
    /// non-empty provider and one non-empty model around the FIRST slash, or
    /// nil. Anything after a second slash belongs to the model id.
    private static func legacyModelIdentity(_ value: String) -> String? {
        let parts = value
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count == 2,
              let provider = nonEmptyComponent(parts[0]),
              let model = nonEmptyComponent(parts[1]) else { return nil }
        return "\(provider)/\(model)"
    }

    private static func nonEmptyComponent(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Non-secret backend implied by OpenCode's stored model identity — the
    /// `providerID` of the installed structured `session.model`, or the first
    /// half of the historical `provider/model` string.
    public static func backendProvider(model: String?) -> String? {
        guard let identity = modelIdentity(fromStoredValue: model) else { return nil }
        // `modelIdentity` only ever returns a canonical `provider/model`, so the
        // first component is a non-empty provider.
        return identity.split(separator: "/", maxSplits: 1).first.map(String.init)
    }

    // MARK: - Liveness (mirrors HermesProviderScanService / HermesSessionRules)

    /// How this row's liveness reads against OBSERVED evidence.
    public enum Liveness: Equatable, Sendable {
        /// An `opencode` process is running AND this row's recorded activity is
        /// inside the live window: the conversation is in play now.
        case live
        /// The process listing was obtained and this row is not in play, so it
        /// is a durable closed conversation. Exports the non-live status.
        case notLive
        /// The process listing itself could not be obtained. The row must export
        /// the non-live `unknown` status — never `live` (which would be
        /// fabrication) and never a silent `dead` (which would be a lie about a
        /// database we simply could not corroborate).
        case unobserved
    }

    /// Whether a process's executable is OpenCode.
    ///
    /// Matched on the BASENAME the kernel reports, so `/opt/homebrew/bin/opencode`
    /// and a Cellar path like `/opt/homebrew/Cellar/opencode/1.18.30_2/bin/opencode`
    /// both qualify. Distinct executables that merely START with `opencode-` do
    /// not: a release artefact is version-stamped (`opencode-1.18.30`) or
    /// platform-stamped (`opencode-darwin-arm64`), whereas a sibling checkout such
    /// as `opencode-provider` is a different program — and matching on a bare
    /// prefix would have counted it as a running OpenCode.
    public static func isOpenCodeExecutable(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        if name == "opencode" { return true }
        guard name.hasPrefix("opencode-") else { return false }
        let suffix = name.dropFirst("opencode-".count)
        guard !suffix.isEmpty else { return false }
        if suffix.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        return ["darwin", "linux", "windows"].contains { suffix.hasPrefix($0) }
    }

    /// Whether any observed process is OpenCode.
    public static func isOpenCodeRunning(in observations: [OpenCodeProcessObservation]) -> Bool {
        observations.contains { isOpenCodeExecutable($0.executablePath) }
    }

    /// Liveness from two independent pieces of evidence: an observed `opencode`
    /// process, and the row's own recorded recency.
    ///
    /// Hermes does the same thing with `runningGatewayProfiles` + `isWorking`:
    /// a row is live because a process was OBSERVED, never because a status
    /// column said so. A non-authoritative observation is its own answer
    /// (`unobserved`), not a quiet `notLive` — that distinction is what keeps a
    /// transient `ps` failure from silently marking everything dead.
    ///
    /// The window is applied symmetrically (a stamp a few seconds into the
    /// future is clock skew, not death), mirroring `HermesSessionRules.isWorking`.
    public static func liveness(
        row: OpenCodeSessionReader.Row,
        now: Date,
        openCodeProcessRunning: Bool,
        processObservationIsAuthoritative: Bool,
        liveActivityWindow: TimeInterval = DomainTiming.OpenCode.liveActivityWindow
    ) -> Liveness {
        guard processObservationIsAuthoritative else { return .unobserved }
        guard openCodeProcessRunning else { return .notLive }
        let age = now.timeIntervalSince(row.updatedAt)
        return age >= -5 && age <= liveActivityWindow ? .live : .notLive
    }

    // MARK: - Roster

    /// Whether a row belongs in the published roster.
    ///
    /// Archived sessions are closed conversations the owner filed away. Rows
    /// whose latest recorded activity is older than `recencyWindow` are durable
    /// history rather than sessions in play — the Hermes precedent publishes the
    /// profile's CURRENT session, not its whole transcript tree.
    public static func isRostered(
        _ row: OpenCodeSessionReader.Row,
        now: Date,
        recencyWindow: TimeInterval = DomainTiming.OpenCode.rosterRecencyWindow
    ) -> Bool {
        guard !row.isArchived, row.totalTokens != nil else { return false }
        let age = now.timeIntervalSince(row.updatedAt)
        return age >= -recencyWindow && age <= recencyWindow
    }

    /// Root rows: unparented sessions, plus children whose parent is outside the
    /// bounded read. Promoting an orphan keeps a child from vanishing just
    /// because its parent fell past the row cap.
    ///
    /// The result is capped at `DomainTiming.OpenCode.publishedRootLimit`
    /// (newest activity first): the peer payload decode bound is shared by every
    /// provider, and durable history can run to hundreds of rows.
    public static func rosterRoots(
        _ rows: [OpenCodeSessionReader.Row],
        now: Date,
        recencyWindow: TimeInterval = DomainTiming.OpenCode.rosterRecencyWindow,
        limit: Int = DomainTiming.OpenCode.publishedRootLimit
    ) -> [OpenCodeSessionReader.Row] {
        roots(of: rows.filter { isRostered($0, now: now, recencyWindow: recencyWindow) }, limit: limit)
    }

    /// The published roster under OBSERVED process evidence — the display half
    /// of liveness.
    ///
    /// The roster describes what is running NOW, not durable history, so the
    /// process observation decides:
    ///
    /// - Authoritative listing, no `opencode` process: NOTHING is live, so zero
    ///   roots publish — immediately, and regardless of the 24h durable recency
    ///   window. A conversation touched seconds ago with no process behind it
    ///   is a closed conversation, not a branch in play.
    /// - Authoritative listing, process running: only rows INSIDE
    ///   `DomainTiming.OpenCode.liveActivityWindow` publish. Liveness narrows
    ///   the recency roster; it never widens it, so archived rows and quiet
    ///   durable history stay out exactly as before.
    /// - Unobserved listing (`processObservationIsAuthoritative == false`): no
    ///   row can be CONFIRMED closed, so the fail-closed recency roster is
    ///   preserved unchanged — `materialize` labels those rows `unknown`, never
    ///   a confident death.
    ///
    /// The ledger sweep, the ledger history and the weekly closed totals are
    /// independent of this gate by construction: the sweep pages by its own day
    /// window and the accumulator carries closed contributions, so narrowing
    /// the roster never rewrites the week's facts.
    public static func rosterRoots(
        _ rows: [OpenCodeSessionReader.Row],
        now: Date,
        openCodeProcessRunning: Bool,
        processObservationIsAuthoritative: Bool,
        recencyWindow: TimeInterval = DomainTiming.OpenCode.rosterRecencyWindow,
        limit: Int = DomainTiming.OpenCode.publishedRootLimit
    ) -> [OpenCodeSessionReader.Row] {
        guard processObservationIsAuthoritative else {
            // Fail closed: an unreadable listing proves nothing about death.
            return rosterRoots(rows, now: now, recencyWindow: recencyWindow, limit: limit)
        }
        guard openCodeProcessRunning else { return [] }
        let live = rows.filter { row in
            guard isRostered(row, now: now, recencyWindow: recencyWindow) else { return false }
            return liveness(
                row: row,
                now: now,
                openCodeProcessRunning: true,
                processObservationIsAuthoritative: true,
                liveActivityWindow: DomainTiming.OpenCode.liveActivityWindow
            ) == .live
        }
        return roots(of: live, limit: limit)
    }

    /// Unparented rows plus orphans whose parent fell outside the candidate
    /// set, newest activity first, capped. Shared by the recency roster and the
    /// process-gated roster so cap and order cannot drift between them.
    private static func roots(
        of rostered: [OpenCodeSessionReader.Row],
        limit: Int
    ) -> [OpenCodeSessionReader.Row] {
        let presentIDs = Set(rostered.map(\.id))
        let roots = rostered
            .filter { row in
                guard let parentID = row.parentID else { return true }
                return !presentIDs.contains(parentID)
            }
            .sorted(by: recencyOrder)
        return Array(roots.prefix(max(0, limit)))
    }

    /// Children of one parent in spawn order. Recent activity is a conservative
    /// proxy for OpenCode child liveness (its sessions are durable, not process-
    /// backed); keep up to 200 recent rows plus 12 older history entries.
    /// The 224-child peer safety ceiling remains above this publication bound.
    public static func children(
        of parentID: String,
        rows: [OpenCodeSessionReader.Row],
        now: Date = Date(),
        cap: Int = DomainTiming.OpenCode.childDisplayCap
    ) -> [OpenCodeSessionReader.Row] {
        let spawnOrdered = rows
            .filter { !$0.isArchived && $0.parentID == parentID && $0.totalTokens != nil }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
        let surfaced = SubagentStatusRules.surfacedChildIDs(
            candidates: spawnOrdered.map { row in
                let age = now.timeIntervalSince(row.updatedAt)
                return (id: row.id,
                        isActive: age >= -DomainTiming.OpenCode.liveActivityWindow && age <= DomainTiming.OpenCode.liveActivityWindow,
                        lastActiveAt: row.updatedAt)
            },
            cap: cap
        )
        return spawnOrdered.filter { surfaced.contains($0.id) }
    }

    // MARK: - Weekly split

    /// One session's contribution to a calendar week.
    public struct WeekTotals: Equatable, Sendable {
        public let tokens: Int
        public let inputTokens: Int
        public let cacheReadTokens: Int
        public let cacheWriteTokens: Int
        public let costUSD: Double

        public init(
            tokens: Int,
            inputTokens: Int,
            cacheReadTokens: Int,
            cacheWriteTokens: Int,
            costUSD: Double
        ) {
            self.tokens = tokens
            self.inputTokens = inputTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheWriteTokens = cacheWriteTokens
            self.costUSD = costUSD
        }

        public static let zero = WeekTotals(
            tokens: 0,
            inputTokens: 0,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            costUSD: 0
        )
    }

    /// A week's answer for one session: an EXACT sum over that week's message
    /// rows, or an explicit "we could not read it".
    ///
    /// There is no third, approximate case. The lane previously attributed a
    /// session's LIFETIME counters to the week it started in, which under-counted
    /// a session used heavily today and over-counted a session created Monday.
    /// Presenting that approximation anywhere would be worse than presenting
    /// nothing, so the type makes it unrepresentable.
    public enum WeekSplit: Equatable, Sendable {
        case exact(WeekTotals)
        /// Message data could not be parsed for this window. Consumers must
        /// render "unavailable", never the zero.
        case unavailable

        public var totals: WeekTotals {
            switch self {
            case .exact(let totals): return totals
            case .unavailable: return .zero
            }
        }

        public var isExact: Bool {
            if case .exact = self { return true }
            return false
        }
    }

    /// The exact weekly split for one session, from the summed message rows.
    /// Returns nil (→ `.unavailable`) when the summed counters are implausible,
    /// so a corrupt week is never presented as an exact one.
    public static func weekTotals(from tokens: OpenCodeSessionReader.MessageTokens) -> WeekTotals? {
        guard let total = canonicalTokenTotal(
            input: tokens.input,
            output: tokens.output,
            cacheRead: tokens.cacheRead,
            cacheWrite: tokens.cacheWrite
        ) else { return nil }
        return WeekTotals(
            tokens: total,
            inputTokens: tokens.input,
            cacheReadTokens: tokens.cacheRead,
            cacheWriteTokens: tokens.cacheWrite,
            costUSD: tokens.cost.isFinite ? max(0, tokens.cost) : 0
        )
    }

    /// Collapses a reader outcome into the published split.
    public static func weekSplit(from outcome: OpenCodeSessionReader.MessageUsageOutcome) -> WeekSplit {
        switch outcome {
        case .usage(let tokens, _):
            guard let totals = weekTotals(from: tokens) else { return .unavailable }
            return .exact(totals)
        case .malformed, .truncated, .unavailable:
            return .unavailable
        }
    }

    /// Newest activity first, then id, so rows never reshuffle between scans.
    public static func recencyOrder(
        _ lhs: OpenCodeSessionReader.Row,
        _ rhs: OpenCodeSessionReader.Row
    ) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.id < rhs.id
    }

    // MARK: - Ledger ingestion vocabulary (Plan 4)

    /// The provider bucket for "no identity was established". The SAME bucket
    /// vocabulary the Hermes lane uses, so an aggregate over both lanes can be
    /// grouped without either lane inventing its own spelling.
    public static let unknownProvider = "unknown"
    /// The model bucket for "no identity was established".
    public static let unspecifiedModel = "unspecified"

    /// OpenCode money vocabulary.
    ///
    /// OpenCode's `cost` is the PROVIDER'S OWN report. Nothing in `session` or
    /// `message` proves a billing class, an actual charge or a subscription
    /// route, so every OpenCode amount is `sourceReportedUnknown` — and every
    /// surface that renders it must say "reported", never "estimated" and never
    /// a charge.
    public enum Money {
        public static let displayLabel = "reported cost"
        public static let sessionSuffix = "reported"

        /// What a cost cell's amount IS, per lane.
        ///
        /// A cost column is far too narrow to carry the semantics, so every
        /// amount surface attaches them as a tooltip — and it reads them HERE,
        /// from the same vocabulary the ledger writes, so no surface can
        /// describe an OpenCode report as a Visualizer estimate. A reported
        /// amount is never an estimate and never a charge, including on the
        /// owner-confirmed subscription routes: the route proves the billing
        /// class, never the money semantics of the reported amount.
        static let apiReportedCostLabel = "API-reported cost"
        static let openCodeReportedCostLabel =
            "OpenCode-reported amount (\(displayLabel)); billing semantics unknown"
        static let visualizerEstimateLabel = "Visualizer estimate"
        static let peerSnapshotLabel = "Reported by the peer snapshot"

        public static func costCellLabel(provider: SessionProvider) -> String {
            switch provider {
            case .claude: return apiReportedCostLabel
            case .opencode: return openCodeReportedCostLabel
            case .codex, .hermes, .antigravity: return visualizerEstimateLabel
            }
        }

        /// The same vocabulary for a surface that carries the lane as the
        /// payload's OWN token — a peer row exports `provider` as a string, and
        /// a row whose lane is missing is still not a Visualizer calculation.
        public static func costCellLabel(peerProvider: String?) -> String {
            guard let lane = peerProvider?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(), !lane.isEmpty else { return peerSnapshotLabel }
            switch lane {
            case SessionProvider.claude.rawValue: return apiReportedCostLabel
            case SessionProvider.opencode.rawValue: return openCodeReportedCostLabel
            case SessionProvider.codex.rawValue, SessionProvider.hermes.rawValue:
                return visualizerEstimateLabel
            default: return peerSnapshotLabel
            }
        }
    }

    /// The billing class OpenCode's own storage proves. The owner has confirmed
    /// exactly TWO provider routes as subscription coding plans
    /// (`OpenCodeLedgerSubscriptionRoutes`): everything measured on those routes
    /// is subscription-covered usage. Every OTHER route — including a bare
    /// provider name such as `anthropic` — proves no billing class at all and
    /// stays in the `unknown` bucket unless separate evidence already proved
    /// metered API.
    ///
    /// The comparison is on the full normalized route id, so `ZAI-Coding-Plan`
    /// and `zai-coding-plan` are the same route while a near-miss such as
    /// `zai-coding-plan-extra` is deliberately NOT a subscription route.
    ///
    /// s127: the owner's route rule (`UsageBillingRouteRules`) now decides, so
    /// the two coding-plan routes stay subscription while `deepseek` is metered
    /// API and `anthropic` is the Claude subscription. A route the rule does
    /// not know stays `unknown`.
    public static func ledgerBillingClass(provider: String?) -> BillingClass {
        UsageBillingRouteRules.route(provider: provider, baseURL: nil).billingClass
    }

    /// The accounting day one message instant belongs to, or nil when the stamp
    /// cannot be trusted (`date(fromDatabaseInteger:)`'s plausibility window is
    /// the authority — a 1970 row or a year-50000 timer is refused rather than
    /// attributed to a fabricated day).
    public static func ledgerDayKey(forMessageMs milliseconds: Int64) -> String? {
        guard date(fromDatabaseInteger: milliseconds) != nil else { return nil }
        return AccountingCalendar.dayKey(forMs: milliseconds)
    }

    /// Whether a message stamp can be attributed: a usable instant that is not
    /// further ahead of the observing clock than the reviewed skew window.
    public static func ledgerTimestampIsUsable(
        _ milliseconds: Int64,
        observedAtMs: Int64,
        maximumFutureSkewMilliseconds: Int64 = DomainTiming.OpenCode.ledgerMaximumFutureSkewMilliseconds
    ) -> Bool {
        guard ledgerDayKey(forMessageMs: milliseconds) != nil else { return false }
        let (ceiling, overflow) = observedAtMs.addingReportingOverflow(maximumFutureSkewMilliseconds)
        guard !overflow else { return false }
        return milliseconds <= ceiling
    }

    /// The half-open accounting-zone instant bounds of a closed accounting-day range:
    /// the first day's local midnight up to (but excluding) the local midnight
    /// after the last day. Plan 2's zone is the authority, so a DST day is
    /// covered by its own real length and never by a fixed 24-hour shift.
    public static func ledgerWindowMilliseconds(
        fromDayKey: String,
        throughDayKey: String
    ) -> (fromMs: Int64, toMs: Int64)? {
        guard let distance = AccountingCalendar.dayKeyDistance(from: fromDayKey, to: throughDayKey),
              distance >= 0,
              distance + 1 <= DomainTiming.OpenCode.ledgerWindowDayLimit,
              let from = AccountingCalendar.date(fromDayKey: fromDayKey),
              let nextStart = ledgerNextDayStart(after: throughDayKey) else { return nil }
        return (fromMs: databaseInteger(from: from), toMs: databaseInteger(from: nextStart))
    }

    /// The trailing closed window of `dayCount` accounting days ending on the
    /// accounting day of `endingAtMs`.
    public static func ledgerDayWindow(
        endingAtMs: Int64,
        dayCount: Int
    ) -> (fromDayKey: String, throughDayKey: String)? {
        guard dayCount > 0, dayCount <= DomainTiming.OpenCode.ledgerWindowDayLimit else { return nil }
        guard ledgerDayKey(forMessageMs: endingAtMs) != nil else { return nil }
        let through = AccountingCalendar.dayKey(forMs: endingAtMs)
        guard let throughStart = AccountingCalendar.date(fromDayKey: through) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = AccountingCalendar.timeZone
        guard let fromStart = calendar.date(byAdding: .day, value: -(dayCount - 1), to: throughStart) else {
            return nil
        }
        let from = AccountingCalendar.dayKey(for: fromStart)
        guard AccountingCalendar.isValidDayKey(from) else { return nil }
        return (fromDayKey: from, throughDayKey: through)
    }

    /// The local midnight that OPENs the day after `dayKey`.
    static func ledgerNextDayStart(after dayKey: String) -> Date? {
        guard let start = AccountingCalendar.date(fromDayKey: dayKey) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = AccountingCalendar.timeZone
        return calendar.date(byAdding: .day, value: 1, to: start)
    }

    /// The message's own identity, in precedence order: top-level
    /// `providerID` + `modelID`, then the nested structured `model`. BOTH halves
    /// are required — half an identity is not an identity, and a half is never
    /// paired with the other shape's half.
    public static func ledgerMessageIdentity(metadata: OpenCodeMessageMetadata) -> String? {
        if let provider = ledgerIdentityComponent(metadata.providerID),
           let model = ledgerIdentityComponent(metadata.modelID) {
            return "\(provider)/\(model)"
        }
        if let provider = ledgerIdentityComponent(metadata.nestedProviderID),
           let model = ledgerIdentityComponent(metadata.nestedModelID) {
            return "\(provider)/\(model)"
        }
        return nil
    }

    /// `session.model` as a RECONSTRUCTED fallback, or nil when the row cannot
    /// honestly carry it.
    ///
    /// The rule is deliberately strict: the stored session model is a CURRENT
    /// display value, so it is only evidence when the session's own messages
    /// either established no identity at all or established exactly this one.
    /// Two different observed identities — or a single observed identity that
    /// disagrees with the stored value — mean the session used more than this
    /// model, and attributing the stored value would invent history.
    public static func ledgerSessionFallbackIdentity(
        storedSessionModel: String?,
        observedMessageIdentities: [String]
    ) -> String? {
        guard let identity = modelIdentity(fromStoredValue: storedSessionModel) else { return nil }
        let observed = Set(observedMessageIdentities.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty })
        guard observed.count <= 1 else { return nil }
        guard observed.isEmpty || observed.contains(identity) else { return nil }
        return identity
    }

    /// A component that may become part of a ledger identity: non-blank, inside
    /// the store's own identifier bound, and free of control characters.
    static func ledgerIdentityComponent(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= UsageLedgerLimits.maximumIdentifierLength else {
            return nil
        }
        guard trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return trimmed
    }

    /// The five counted dimensions of one message, summed the way `opencode
    /// stats` sums them: input + output + cache read + cache write. Reasoning
    /// keeps its own column and is never added, so a version that folds
    /// reasoning into output cannot double-count it.
    public static func ledgerCanonicalTokenTotal(metadata: OpenCodeMessageMetadata) -> Int64? {
        guard let input = metadata.input,
              let output = metadata.output,
              let cacheRead = metadata.cacheRead,
              let cacheWrite = metadata.cacheWrite else { return nil }
        return ledgerCanonicalTokenTotal(
            input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite
        )
    }

    public static func ledgerCanonicalTokenTotal(
        input: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheWrite: Int64
    ) -> Int64? {
        let maximum: Int64 = 1_000_000_000_000
        var total: Int64 = 0
        for counter in [input, output, cacheRead, cacheWrite] {
            guard counter >= 0, counter <= maximum else { return nil }
            let (next, overflow) = total.addingReportingOverflow(counter)
            guard !overflow, next <= maximum else { return nil }
            total = next
        }
        return total
    }

    /// How a source-reported `tokens.total` relates to the counters this lane
    /// preserves. Both relationships the installed schema can produce are
    /// recognised; anything else is a disagreement, and the counters remain the
    /// evidence in every case.
    public enum LedgerTotalRelationship: String, Equatable, Sendable, CaseIterable {
        /// The reported total is exactly the canonical total: reasoning is a
        /// separate column.
        case consistent
        /// The reported total is the canonical total PLUS reasoning: this
        /// storage layout folds reasoning into its own total.
        case reasoningFoldedIn = "reasoning_folded_in"
        /// The reported total explains neither relationship. The counters are
        /// persisted, the total is not invented from it.
        case disagrees
    }

    public static func ledgerTotalRelationship(
        reportedTotal: Int64,
        canonicalTotal: Int64,
        reasoning: Int64
    ) -> LedgerTotalRelationship {
        if reportedTotal == canonicalTotal { return .consistent }
        if reportedTotal == canonicalTotal + reasoning { return .reasoningFoldedIn }
        return .disagrees
    }

    /// A source-reported cost as exact integer micro-USD, or nil when the value
    /// cannot be one: non-finite, negative, or outside the micro-USD range.
    /// Conversion happens exactly once, here, so no `Double` is ever carried
    /// into a fact.
    public static func ledgerMicroUSD(reportedCost value: Double) -> Int64? {
        guard value.isFinite, value >= 0 else { return nil }
        let scaled = value * 1_000_000
        guard scaled.isFinite, scaled >= 0, scaled <= Double(Int64.max) else { return nil }
        return Int64(scaled.rounded())
    }

    /// The top-level `data` keys this lane is allowed to read. Enumerated
    /// deliberately: everything else OpenCode persists into a message payload —
    /// summary, path, finish, agent, mode, parentID, variant, tool parts,
    /// prompts — is off limits and is never consumed.
    public static let ledgerAllowedMessageKeys: [String] = [
        "role", "type", "providerID", "modelID", "model", "tokens", "cost", "id",
    ]
    public static let ledgerAllowedTokenKeys: [String] = [
        "total", "input", "output", "reasoning", "cache",
    ]
    public static let ledgerAllowedTokenCacheKeys: [String] = ["read", "write"]

    /// Reads one `message.data` document into the bounded observed metadata.
    ///
    /// Fails CLOSED in the same places the weekly sum does — a contradictory or
    /// missing discriminator that carries usage, a present-but-unreadable
    /// `tokens` struct, an invalid cost, malformed or oversized payload bytes —
    /// because a dropped usage row would publish a smaller number that still
    /// called itself exact.
    public static func ledgerMessageParse(
        data: String,
        maximumPayloadBytes: Int = DomainTiming.OpenCode.ledgerMaximumMessagePayloadBytes
    ) -> OpenCodeMessageParse {
        guard data.utf8.count <= maximumPayloadBytes else { return .rejected(.oversizedData) }
        guard let bytes = data.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: bytes) else {
            return .rejected(.malformedJSON)
        }
        guard let object = root as? [String: Any] else { return .notUsage }

        let role = stringValue(object["role"])
        let type = stringValue(object["type"])
        let carriesUsage = object["cost"] != nil || object["tokens"] != nil
        if let role, let type, role != type {
            return carriesUsage ? .rejected(.contradictoryDiscriminator) : .notUsage
        }
        guard let stamp = role ?? type else {
            return carriesUsage ? .rejected(.missingDiscriminatorWithUsage) : .notUsage
        }
        guard stamp == "assistant" else { return .notUsage }

        var costMicroUSD: Int64? = nil
        if let rawCost = object["cost"] {
            guard let number = finiteNumber(rawCost), let micro = ledgerMicroUSD(reportedCost: number) else {
                return .rejected(.invalidCost)
            }
            costMicroUSD = micro
        }

        let nestedModel = object["model"] as? [String: Any]
        var input: Int64? = nil
        var output: Int64? = nil
        var reasoning: Int64? = nil
        var cacheRead: Int64? = nil
        var cacheWrite: Int64? = nil
        var reportedTotal: Int64? = nil
        var hasTokens = false
        if let rawTokens = object["tokens"] {
            hasTokens = true
            guard let tokens = rawTokens as? [String: Any],
                  let inputValue = ledgerTokenCount(tokens["input"]),
                  let outputValue = ledgerTokenCount(tokens["output"]),
                  let reasoningValue = ledgerTokenCount(tokens["reasoning"]),
                  let cache = tokens["cache"] as? [String: Any],
                  let cacheReadValue = ledgerTokenCount(cache["read"]),
                  let cacheWriteValue = ledgerTokenCount(cache["write"]) else {
                return .rejected(.invalidCounter)
            }
            input = inputValue
            output = outputValue
            reasoning = reasoningValue
            cacheRead = cacheReadValue
            cacheWrite = cacheWriteValue
            if let rawTotal = tokens["total"] {
                guard let total = ledgerTokenCount(rawTotal) else { return .rejected(.invalidCounter) }
                reportedTotal = total
            }
        }

        return .usage(OpenCodeMessageMetadata(
            providerID: ledgerIdentityComponent(stringValue(object["providerID"])),
            modelID: ledgerIdentityComponent(stringValue(object["modelID"])),
            nestedProviderID: ledgerIdentityComponent(stringValue(nestedModel?["providerID"])),
            nestedModelID: ledgerIdentityComponent(stringValue(nestedModel?["id"])),
            input: input,
            output: output,
            reasoning: reasoning,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            reportedTotal: reportedTotal,
            costMicroUSD: costMicroUSD,
            hasTokens: hasTokens
        ))
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        return string
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func ledgerTokenCount(_ value: Any?) -> Int64? {
        // Well above any real window, well below the canonical ceiling, so a
        // nonsense counter is rejected instead of silently wrapping.
        let maximum = 1e15
        guard let number = finiteNumber(value), number >= 0, number <= maximum else { return nil }
        return Int64(number.rounded())
    }
}

// MARK: - Ledger message vocabulary

/// How a message row's discriminator reads. OpenCode 1.18.30 stamps `role`; the
/// older storage layout stamped `type`.
public enum OpenCodeMessageDiscriminator: String, Equatable, Sendable, CaseIterable {
    case assistant
    case other
    case unknown
}

/// Why a `message.data` payload could not become a measurement. Typed, so a
/// notice can never carry payload prose.
public enum OpenCodeMessageRejection: String, Equatable, Sendable, CaseIterable {
    case malformedJSON = "malformed_json"
    case oversizedData = "oversized_data"
    case missingDiscriminatorWithUsage = "missing_discriminator_with_usage"
    case contradictoryDiscriminator = "contradictory_discriminator"
    case invalidCounter = "invalid_counter"
    case invalidCost = "invalid_cost"
}

/// The bounded observed metadata one `message.data` payload may contribute.
///
/// STRUCTURALLY PRIVATE: there is no field for a prompt, a part, a summary, a
/// path, a title, a project id, an agent/mode name, a finish reason or any raw
/// JSON, so none of them can reach a fact even by mistake.
public struct OpenCodeMessageMetadata: Equatable, Sendable {
    public let providerID: String?
    public let modelID: String?
    public let nestedProviderID: String?
    public let nestedModelID: String?
    public let input: Int64?
    public let output: Int64?
    public let reasoning: Int64?
    public let cacheRead: Int64?
    public let cacheWrite: Int64?
    /// The source-reported `tokens.total`, retained ONLY so the counters can be
    /// validated against it. It is never persisted as a total.
    public let reportedTotal: Int64?
    public let costMicroUSD: Int64?
    /// Whether a `tokens` struct was present at all. A present struct with no
    /// counters is impossible (the parse rejects a partial one); an absent
    /// struct is a revisable partial row, never an exact zero.
    public let hasTokens: Bool

    public init(
        providerID: String? = nil,
        modelID: String? = nil,
        nestedProviderID: String? = nil,
        nestedModelID: String? = nil,
        input: Int64? = nil,
        output: Int64? = nil,
        reasoning: Int64? = nil,
        cacheRead: Int64? = nil,
        cacheWrite: Int64? = nil,
        reportedTotal: Int64? = nil,
        costMicroUSD: Int64? = nil,
        hasTokens: Bool = false
    ) {
        self.providerID = providerID
        self.modelID = modelID
        self.nestedProviderID = nestedProviderID
        self.nestedModelID = nestedModelID
        self.input = input
        self.output = output
        self.reasoning = reasoning
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reportedTotal = reportedTotal
        self.costMicroUSD = costMicroUSD
        self.hasTokens = hasTokens
    }
}

/// One message row's ledger-relevant outcome.
public enum OpenCodeMessageParse: Equatable, Sendable {
    /// Not a usage-carrying row: another message kind, or a payload with no
    /// usage evidence. Contributes nothing and is NOT a failure.
    case notUsage
    /// A usable assistant row, reduced to the allowed metadata.
    case usage(OpenCodeMessageMetadata)
    /// The row cannot be attributed. Typed, so the reason survives without the
    /// payload.
    case rejected(OpenCodeMessageRejection)

    public var metadata: OpenCodeMessageMetadata? {
        if case .usage(let metadata) = self { return metadata }
        return nil
    }

    public var rejection: OpenCodeMessageRejection? {
        if case .rejected(let rejection) = self { return rejection }
        return nil
    }
}
