import Foundation

// #211: "who used what". One bounded, read-only ledger read per date range
// gives every combination of tool, machine, profile, project, provider, model
// and session that carries usage. Opening a row, its breakdown by everything
// else and the sessions behind it are then additions over the same rows, so
// they agree with the total by construction and need no further query.
//
// Prices and projects are the ledger engine's own (`UsageLedgerQueryEngine`):
// nothing here prices a fact or decides whose project a folder is.

/// The dates a drill-down covers.
public enum UsageDrilldownRange: Hashable, Sendable {
    /// Exactly the days, and the weekly-only totals, of that usage report.
    case period(UsageReportPeriod)
    /// Accounting days, both included (`YYYY-MM-DD`). A total recorded only
    /// for a whole week counts when every day of that week is in the range.
    case days(from: String, to: String)
    /// The chart's inclusive accounting dates, eligible weeks and all active filters.
    case analytics(DesktopUsageAnalytics.DrilldownRequest)
    /// Everything in the ledger, up to today.
    case allTime
}

/// Usage that was added up: tokens, records, money by kind and price gaps.
public struct UsageDrilldownAmount: Equatable, Sendable {
    // tokens, input, output, cache read, cache write, reasoning, calls, tool
    // calls, active ms, records, recorded price, estimated price, reported
    // price, tokens without a report price, records at the person's own price,
    // tokens without a local price
    var counts = SIMD16<Int64>()
    // records per `Gap.allCases` (7), then per quality (5)
    var evidence = SIMD16<Int64>()
    // amount and records of each money kind (4 + 4), the price sources (4),
    // estimated pay-per-use spend, total pay-per-use spend
    var money = SIMD16<Int64>()

    static let zero = UsageDrilldownAmount()

    static func += (lhs: inout Self, rhs: Self) {
        lhs.counts &+= rhs.counts
        lhs.evidence &+= rhs.evidence
        lhs.money &+= rhs.money
    }

    public var tokens: Int { Int(counts[0]) }
    public var records: Int { Int(counts[9]) }
    public var isEmpty: Bool { counts[9] == 0 }

    public var price: UsageReportDashboard.APIPrice {
        .init(recordedMicroUSD: counts[10], estimatedMicroUSD: counts[11], reportedMicroUSD: counts[12],
              unpricedTokens: counts[13])
    }

    /// Records whose usage could not be priced, whatever the reason.
    public var unpricedRecords: Int {
        UsagePricingResolution.Gap.allCases.indices.reduce(0) { $0 + Int(evidence[$1]) }
    }

    public func records(with gap: UsagePricingResolution.Gap) -> Int {
        UsagePricingResolution.Gap.allCases.firstIndex(of: gap).map { Int(evidence[$0]) } ?? 0
    }

    static let moneyKinds = UsageLedgerLift.moneyKinds

    /// The same usage as a report totals block, for the shared money and
    /// accuracy wording.
    public var totals: UsageReportTotals {
        func micro(_ value: Int64) -> MicroUSD { (try? MicroUSD(max(0, value))) ?? .zero }
        var byKind: [MoneyKind: MicroUSD] = [:]
        for (index, kind) in Self.moneyKinds.enumerated() where money[index] > 0 || money[index + 4] > 0 {
            byKind[kind] = micro(money[index])
        }
        let gaps = UsagePricingResolution.Gap.allCases.count
        var qualities: [MeasurementQuality: Int] = [:]
        for (index, quality) in UsageLedgerRollups.qualities.enumerated() where evidence[gaps + index] > 0 {
            qualities[quality] = Int(evidence[gaps + index])
        }
        return UsageReportTotals(
            totalTokens: tokens, inputTokens: Int(counts[1]), outputTokens: Int(counts[2]),
            cacheReadTokens: Int(counts[3]), cacheWriteTokens: Int(counts[4]), reasoningTokens: Int(counts[5]),
            apiCalls: Int(counts[6]), toolCalls: Int(counts[7]), activeMilliseconds: Int(counts[8]), factCount: records,
            moneyByKind: byKind,
            moneyBasis: UsageMoneyBasis(toolEstimate: micro(money[8]), visualizerEstimate: micro(money[9]),
                                        visualizerEquivalent: micro(money[10]), unattributedEquivalent: micro(money[11])),
            reportPrice: price, qualityCounts: qualities, rateMissingFacts: records(with: .rateMissing),
            userPricedFacts: counts[14], noPriceTokens: counts[15]
        )
    }
}

/// The rows a person opened, outermost first: at most one per dimension.
public struct UsageDrilldownFilter: Hashable, Sendable {
    public struct Step: Hashable, Sendable {
        public let dimension: UsageReportDimension
        /// The ledger's own value; nil is usage recorded without one.
        public let key: String?

        public init(_ dimension: UsageReportDimension, _ key: String?) {
            self.dimension = dimension
            // Project grouping uses the same explicit "No project" key
            // for every tool, including CLI rows without a known repository.
            self.key = dimension == .project && key == "" ? UsageProjectAssignments.noProjectPrefix
                : key.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    public private(set) var steps: [Step]

    public init(_ steps: [Step] = []) {
        self.steps = []
        for step in steps { self = opening(step) }
    }

    /// Raw ledger values, as a chart holds them. nil leaves a dimension open;
    /// an empty string asks for the usage recorded without that value.
    public init(machine: String? = nil, harness: String? = nil, profile: String? = nil, project: String? = nil,
                model: String? = nil, provider: String? = nil) {
        let given: [(UsageReportDimension, String?)] = [(.project, project), (.model, model), (.harness, harness),
                                                        (.profile, profile), (.provider, provider), (.machine, machine)]
        self.init(given.compactMap { dimension, value in value.map { Step(dimension, $0) } })
    }

    public func opening(_ step: Step) -> Self {
        guard UsageDrilldownUsage.dimensions.contains(step.dimension) else { return self }
        var copy = self
        copy.steps.removeAll { $0.dimension == step.dimension }
        copy.steps.append(step)
        return copy
    }

    public func removing(_ dimension: UsageReportDimension) -> Self {
        var copy = self
        copy.steps.removeAll { $0.dimension == dimension }
        return copy
    }

    public func step(_ dimension: UsageReportDimension) -> Step? { steps.first { $0.dimension == dimension } }
}

/// All usage of one range, held in memory (`UsageDrilldownReader.read`).
public struct UsageDrilldownUsage: Sendable {
    /// Every dimension a row can be opened by, in the order they are listed.
    public static let dimensions: [UsageReportDimension] = [.project, .model, .harness, .profile, .provider, .machine, .childSession]

    /// One combination of values. The ids index `values`; 0 is "not recorded".
    struct Cell: Sendable {
        var ids = SIMD8<Int32>()      // `dimensions` order, then the parent session
        var billing: BillingClass
        /// Usage beyond the session limit: counted everywhere, listed nowhere.
        var isUnlisted = false
        var amount = UsageDrilldownAmount()
        var firstMs: Int64?
        var lastMs: Int64?
    }

    static let sessionSlot = 6
    static let parentSlot = 7

    /// Sorted by session id, so one pass can count distinct sessions.
    let cells: [Cell]
    /// Per slot of `Cell.ids`; the parent slot shares the session values.
    let values: [[String?]]
    public let fromDay: String
    public let toDay: String
    public let importedMachines: UsageLedgerMachineImport.ImportedMachines
    var t3ByMachine: [String: Set<String>] = [:]

    static func slot(_ dimension: UsageReportDimension) -> Int? { dimensions.firstIndex(of: dimension) }

    /// The recorded values of a dimension, in no particular order.
    public func keys(_ dimension: UsageReportDimension) -> [String] {
        Self.slot(dimension).map { values[$0].compactMap { $0 } } ?? []
    }

    // MARK: Breakdown

    public struct Row: Sendable {
        public let key: String?
        public internal(set) var amount: UsageDrilldownAmount
        /// Distinct sessions with usage in this row.
        public internal(set) var sessions: Int
    }

    public struct Session: Sendable {
        public let key: String?
        public internal(set) var amount = UsageDrilldownAmount()
        public internal(set) var firstMs: Int64?
        public internal(set) var lastMs: Int64?
        /// The values this session used, the one with most tokens first.
        public internal(set) var parts: [UsageReportDimension: [String]] = [:]
        /// The session that started this one, when another did.
        public internal(set) var parent: String?
        public internal(set) var launchedByT3 = false
    }

    public struct Breakdown: Sendable {
        public let total: UsageDrilldownAmount
        public let classes: [BillingClass: UsageDrilldownAmount]
        /// Complete lists: each dimension's rows add up to `total`.
        public let rows: [UsageReportDimension: [Row]]
        /// With `unlisted`, these add up to `total` too.
        public let sessions: [Session]
        public let unlisted: UsageDrilldownAmount
        /// The sessions the opened session started, with their whole usage in
        /// the range. Not part of `total`: they are sessions of their own.
        public let started: [Session]
    }

    /// The usage inside `filter`, by everything else. `scope` counts the
    /// report's billing classes; `both` also counts usage with no billing
    /// type, which `classes[.unknown]` states separately.
    public func breakdown(_ filter: UsageDrilldownFilter = .init(), scope: UsageBillingScope = .both) -> Breakdown {
        breakdown(filter, counted: Self.countedClasses(scope))
    }

    /// The headline and billing split of the whole range, in the report's own
    /// shape: usage with no billing type stays apart from the totals.
    public func reportDetails(scope: UsageBillingScope) -> UsageReportDetails {
        let all = breakdown(), scoped = breakdown(.init(), counted: Set(scope.includedBillingClasses))
        var details = UsageReportDetails(classTotals: all.classes.mapValues(\.totals),
                                         sessionCount: scoped.sessions.filter { $0.key != nil }.count,
                                         sessionCountIsLowerBound: !scoped.unlisted.isEmpty)
        details.classAPIPrice = all.classes.mapValues(\.price)
        if let metered = all.classes[.meteredAPI], metered.money[13] > 0 {
            details.payPerUse = .init(microUSD: metered.money[13], isEstimate: metered.money[12] > 0)
        }
        if all.classes[.unknown] != nil {
            let unknown = breakdown(.init(), counted: [.unknown])
            for dimension in [UsageReportDimension.harness, .profile, .model] {
                details.unknownShares[dimension] = UsageReportDetailSource.ordered((unknown.rows[dimension] ?? []).map {
                    .init(key: UsageReportDetails.publishedKey(dimension: dimension, raw: $0.key), totals: $0.amount.totals)
                })
            }
        }
        return details
    }

    private func breakdown(_ filter: UsageDrilldownFilter, counted: Set<BillingClass>) -> Breakdown {
        var wanted: [(slot: Int, id: Int32)] = []
        for step in filter.steps {
            guard let slot = Self.slot(step.dimension) else { continue }
            wanted.append((slot, id(step, slot: slot) ?? -1))
        }
        var total = UsageDrilldownAmount(), unlisted = UsageDrilldownAmount()
        var classes: [BillingClass: UsageDrilldownAmount] = [:]
        var table = values.prefix(Self.sessionSlot).map { slot in slot.map { Row(key: $0, amount: .zero, sessions: 0) } }
        var lastSession = values.prefix(Self.sessionSlot).map { [Int32](repeating: -1, count: $0.count) }
        var sessions = SessionCollector(usage: self), started = SessionCollector(usage: self)
        let opened = wanted.first { $0.slot == Self.sessionSlot && $0.id > 0 }?.id

        for cell in cells where counted.contains(cell.billing) {
            if let opened, cell.ids[Self.parentSlot] == opened, cell.ids[Self.sessionSlot] != opened, !cell.isUnlisted { started.add(cell) }
            guard wanted.allSatisfy({ cell.ids[$0.slot] == $0.id && !(cell.isUnlisted && $0.slot == Self.sessionSlot) }) else { continue }
            total += cell.amount
            classes[cell.billing, default: .zero] += cell.amount
            let session = cell.ids[Self.sessionSlot]
            for slot in 0..<Self.sessionSlot {
                let value = Int(cell.ids[slot])
                table[slot][value].amount += cell.amount
                if session > 0, lastSession[slot][value] != session {
                    lastSession[slot][value] = session
                    table[slot][value].sessions += 1
                }
            }
            if cell.isUnlisted { unlisted += cell.amount } else { sessions.add(cell) }
        }
        var rows: [UsageReportDimension: [Row]] = [:]
        for (slot, dimension) in Self.dimensions.prefix(Self.sessionSlot).enumerated() {
            rows[dimension] = table[slot].filter { !$0.amount.isEmpty }
        }
        return Breakdown(total: total, classes: classes, rows: rows, sessions: sessions.finish(), unlisted: unlisted, started: started.finish())
    }

    /// Whether a session has usage of its own here, not only a mention as the
    /// one that started another.
    func hasSession(_ key: String, scope: UsageBillingScope) -> Bool {
        guard let id = values[Self.sessionSlot].firstIndex(of: key).map(Int32.init) else { return false }
        let counted = Self.countedClasses(scope)
        return cells.contains { $0.ids[Self.sessionSlot] == id && counted.contains($0.billing) }
    }

    static func countedClasses(_ scope: UsageBillingScope) -> Set<BillingClass> {
        Set(scope.includedBillingClasses + (scope == .both ? [.unknown] : []))
    }

    private func id(_ step: UsageDrilldownFilter.Step, slot: Int) -> Int32? {
        guard let key = step.key.map({ Self.ledgerKey($0, dimension: step.dimension) }) else { return 0 }
        return values[slot].firstIndex(of: key).map(Int32.init)
    }

    /// The engine's spelling of a value (`UsageLedgerGrouping.sqlExpression`).
    static func ledgerKey(_ key: String, dimension: UsageReportDimension) -> String {
        switch dimension {
        case .project: return key.lowercased()
        case .provider where ["openai", "openai-codex"].contains(key.lowercased()): return "openai"
        default: return key
        }
    }

    /// Adds the cells of one session after another (cells are in session order).
    private struct SessionCollector {
        let usage: UsageDrilldownUsage
        var list: [Session] = []
        var current: Int32 = -1
        /// Tokens per value of the current session, per slot; few of each.
        var parts = [[(id: Int32, tokens: Int64)]](repeating: [], count: 8)

        init(usage: UsageDrilldownUsage) { self.usage = usage }

        mutating func add(_ cell: Cell) {
            let id = cell.ids[UsageDrilldownUsage.sessionSlot]
            if id != current {
                close()
                current = id
                list.append(Session(key: usage.values[UsageDrilldownUsage.sessionSlot][Int(id)]))
            }
            let last = list.count - 1
            list[last].amount += cell.amount
            if let first = cell.firstMs { list[last].firstMs = min(list[last].firstMs ?? first, first) }
            if let end = cell.lastMs { list[last].lastMs = max(list[last].lastMs ?? end, end) }
            for slot in 0..<8 where slot != UsageDrilldownUsage.sessionSlot && cell.ids[slot] > 0 {
                if let index = parts[slot].firstIndex(where: { $0.id == cell.ids[slot] }) {
                    parts[slot][index].tokens += cell.amount.counts[0]
                } else {
                    parts[slot].append((cell.ids[slot], cell.amount.counts[0]))
                }
            }
        }

        private mutating func close() {
            guard let last = list.indices.last else { return }
            for slot in 0..<8 where !parts[slot].isEmpty {
                let names = parts[slot]
                    .compactMap { part in usage.values[slot][Int(part.id)].map { (name: $0, tokens: part.tokens) } }
                    .sorted { ($1.tokens, $0.name) < ($0.tokens, $1.name) }.map(\.name)
                if slot == UsageDrilldownUsage.parentSlot {
                    list[last].parent = names.first { $0 != list[last].key }
                } else {
                    list[last].parts[UsageDrilldownUsage.dimensions[slot]] = names
                }
                parts[slot].removeAll(keepingCapacity: true)
            }
            if let key = list[last].key, let machines = list[last].parts[.machine], machines.count == 1,
               let tools = list[last].parts[.harness], tools.count == 1,
               tools[0] == UsageHarness.claudeCode.rawValue || tools[0] == UsageHarness.codexCLI.rawValue {
                list[last].launchedByT3 = usage.t3ByMachine[machines[0]]?.contains(key) == true
            }
        }

        mutating func finish() -> [Session] { close(); return list }
    }
}

// MARK: - Reading

/// Reads one range from the ledger, read-only and in one snapshot. Call it off
/// the main thread.
public struct UsageDrilldownReader: Sendable {
    public let ledgerPath: String
    public let measurementSources: [String]
    /// Combinations kept with their session. Beyond it (smallest first) usage
    /// still counts in every breakdown but its session is not listed.
    public var maximumCells = 120_000
    /// In a user-facing report, private peer names make one selectable
    /// row. Programmatic consumers can still group by exact ledger keys.
    public var combinePrivateNames = false
    var projectAssignments: [String: String]?
    var projectGroups: [String: [String]]?

    public init(ledgerPath: String, measurementSources: [String]) {
        self.ledgerPath = ledgerPath
        self.measurementSources = measurementSources
    }

    public func read(_ range: UsageDrilldownRange, now: Date = Date(), selfHostedDefaults: UserDefaults = .standard,
                     isCancelled: @escaping () -> Bool = { false }) throws -> UsageDrilldownUsage {
        guard !measurementSources.isEmpty else { throw UsageReportSourceError.reportSourceUnavailable("no_measurement_sources_named") }
        guard FileManager.default.fileExists(atPath: ledgerPath),
              let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath, selfHostedDefaults: selfHostedDefaults) else {
            throw UsageReportSourceError.reportSourceUnavailable("ledger_unavailable")
        }
        defer { store.close() }
        do {
            return try store.withInterrupt(when: isCancelled) {
                // Every part of a long range reads the same snapshot.
                try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) }
                defer { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } }
                return try read(range, store: store, now: now, isCancelled: isCancelled)
            }
        } catch {
            if isCancelled() { throw CancellationError() }
            throw error
        }
    }

    /// One bounded query: some days, and the weeks whose weekly-only totals
    /// may count.
    struct Part: Equatable {
        var from: String
        var to: String
        var weeks: [UsageLedgerWeekSpan]
    }

    /// ISO weeks per query, inside the engine's 64-week and 448-day bounds.
    static let weeksPerPart = 52

    /// Consecutive parts of an inclusive day range, cut after a Sunday so that
    /// no whole week is ever split.
    static func parts(from: String, to: String) throws -> [Part] {
        guard let first = AccountingCalendar.date(fromDayKey: from), AccountingCalendar.isValidDayKey(to) else {
            throw UsageLedgerError.invalidPeriodKey(field: "day", value: from)
        }
        guard from <= to else { throw UsageLedgerError.invalidArgument("period range is reversed") }
        var parts: [Part] = []
        var day = from, week = AccountingCalendar.weekKey(for: first)
        while day <= to {
            var part = Part(from: day, to: to, weeks: [])
            for _ in 0..<Self.weeksPerPart {
                guard let span = UsageLedgerWeekSpan(weekKey: week), span.firstDayKey <= to,
                      let next = AccountingCalendar.weekKey(week, shiftedByWeeks: 1),
                      let monday = AccountingCalendar.dayKey(span.lastDayKey, shiftedByDays: 1) else { day = "~"; break }
                if span.firstDayKey >= from, span.lastDayKey <= to { part.weeks.append(span) }
                part.to = min(to, span.lastDayKey)
                week = next
                day = monday
            }
            parts.append(part)
        }
        return parts
    }

    private func parts(_ range: UsageDrilldownRange, store: UsageLedgerStore, now: Date) throws -> [Part] {
        switch range {
        case .period(let period):
            let window = UsageReportLedgerSource.queryWindow(for: period)
            return [Part(from: window.from, to: window.to, weeks: UsageReportLedgerSource.uncoveredWeeks(for: period))]
        case .days(let from, let to):
            return try Self.parts(from: from, to: to)
        case .analytics(let request):
            return try Self.parts(from: request.fromDay, to: request.toDay).map {
                Part(from: $0.from, to: $0.to, weeks: request.includesWeeklyTotals ? $0.weeks : [])
            }
        case .allTime:
            let bounds = try UsageHistoryCollector.periodBounds(store: store, measurementSources: measurementSources)
            let today = AccountingCalendar.dayKey(for: now)
            let first = [bounds.firstDay, bounds.firstWeek.flatMap { UsageLedgerWeekSpan(weekKey: $0)?.firstDayKey }].compactMap { $0 }.min()
            let last = [today, bounds.lastDay, bounds.lastWeek.flatMap { UsageLedgerWeekSpan(weekKey: $0)?.lastDayKey }].compactMap { $0 }.max()
            return try Self.parts(from: min(first ?? today, today), to: last ?? today)
        }
    }

    private func read(_ range: UsageDrilldownRange, store: UsageLedgerStore, now: Date, isCancelled: () -> Bool) throws -> UsageDrilldownUsage {
        let parts = try parts(range, store: store, now: now)
        var cube = Cube(maximumCells: maximumCells, combinePrivateNames: combinePrivateNames)
        var chart: ChartSelection?
        if case .analytics(let request) = range {
            let groups = projectGroups ?? UsageLedgerSettings.groups()
            let aliases = request.project != nil && !groups.isEmpty ? try store.projectAliases() : [:]
            chart = ChartSelection(request, groups: groups, aliases: aliases)
        }
        for part in parts {
            if isCancelled() { throw CancellationError() }
            var filter = UsageLedgerFilter(grain: .day, periodFrom: part.from, periodTo: part.to,
                                           measurementSources: measurementSources, uncoveredWeeks: part.weeks)
            filter.projectAssignments = projectAssignments
            filter.projectGroups = projectGroups
            filter.projectID = chart?.member
            filter.projectMemberBreakdown = chart?.member != nil
            try filter.validate()
            let window = UsageLedgerLift.Window(dayFrom: min(part.from, part.weeks.first?.firstDayKey ?? part.from),
                                                dayTo: max(part.to, part.weeks.last?.lastDayKey ?? part.to))
            try store.withLiftedWindow(window, projectAssignments: projectAssignments, projectGroups: projectGroups) {
                try add(filter, store: store, chart: &chart, to: &cube)
            }
        }
        var usage = cube.finish(from: parts.first?.from ?? "", to: parts.last?.to ?? "",
                                machines: (try? UsageLedgerMachineImport.importedMachines(store: store)) ?? .init())
        usage.t3ByMachine = (try? store.reportT3Sessions()) ?? [:]
        return usage
    }

    /// Chart keys are safe display keys. Reuse the publication's mapping,
    /// including names combined for privacy, without decoding a pseudonym or
    /// copying any raw ledger keys to the chart. Compute each match once.
    private struct ChartSelection {
        struct Test {
            let index: Int
            let matches: (String) -> Bool
            var checked: [String: Bool] = [:]
        }

        var tests: [Test] = []
        /// A member of an assigned group needs the ledger's share calculation.
        /// The normal, unallocated project column contains the group's name.
        var member: String?

        init(_ request: DesktopUsageAnalytics.DrilldownRequest, groups: [String: [String]], aliases: [String: String]) {
            func add(_ dimension: UsageLedgerGrouping, _ key: String?, map: @escaping (String) -> String) {
                guard let key, let index = UsageDrilldownReader.groupings.firstIndex(of: dimension) else { return }
                tests.append(Test(index: index, matches: { map($0) == key }))
            }
            add(.machine, request.key(for: .machine), map: ReadOnlyPseudonym.machine)
            add(.harness, request.key(for: .tool)) { UsageHistoryLabels.tool($0).key }
            add(.provider, request.key(for: .provider)) { UsageHistoryLabels.provider($0).key }
            add(.billingClass, request.key(for: .billing)) { UsageHistoryLabels.billing($0).key }
            add(.model, request.key(for: .model)) { UsageHistoryLabels.model($0).key }
            add(.profile, request.profile) { ReadOnlyPseudonym.make("scope", raw: UsageHistoryDocument.profileEntry($0).raw) }
            if let project = request.project {
                let normalized = UsageLedgerSettings.normalized(groups)
                // Only a single named member can take the allocation path.
                // Hidden names remain a single disjoint selection.
                member = normalized.values.joined().lazy.map { (aliases[$0] ?? $0).lowercased() }.first {
                    normalized[$0] == nil && UsageHistoryDocument.projectEntry($0).raw == $0
                        && ReadOnlyPseudonym.make("project", raw: $0) == project
                }
                if member == nil {
                    add(.project, project) { ReadOnlyPseudonym.make("project", raw: UsageHistoryDocument.projectEntry($0).raw) }
                }
            }
        }

        mutating func accepts(_ names: [String?]) -> Bool {
            for index in tests.indices {
                let slot = tests[index].index
                let value = names[slot]
                guard let raw = value ?? (UsageDrilldownReader.groupings[slot] == .model ? "unknown" : nil) else { return false }
                if let match = tests[index].checked[raw] {
                    if !match { return false }
                } else {
                    let match = tests[index].matches(raw)
                    tests[index].checked[raw] = match
                    if !match { return false }
                }
            }
            return true
        }
    }

    private static let groupings: [UsageLedgerGrouping] =
        UsageDrilldownUsage.dimensions.map(\.ledgerGrouping) + [.parentSession, .billingClass]

    private func add(_ filter: UsageLedgerFilter, store: UsageLedgerStore, chart: inout ChartSelection?, to cube: inout Cube) throws {
        // Always the fold engine: its rows carry the measures summed below.
        let engine = UsageLedgerQueryEngine(store: store, filter: filter, grain: .day)
        let with = engine.withSQL(grouping: Self.groupings), predicates = engine.predicateSQL()
        let counts = ["s_total_tokens", "s_input_tokens", "s_output_tokens", "s_cache_read_tokens", "s_cache_write_tokens",
                      "s_reasoning_tokens", "s_api_call_count", "s_tool_call_count", "s_active_milliseconds", "n"].map { "sum(f.\($0))" }
            + engine.reportPriceColumns + ["sum(f.up)", "sum(f.npt)"]
        let evidence = UsagePricingResolution.Gap.allCases.map { "sum(f.g_\($0.rawValue))" }
            + UsageLedgerRollups.qualities.map { "sum(CASE WHEN f.quality = '\($0.rawValue)' THEN f.n ELSE 0 END)" }
        let kinds = UsageDrilldownAmount.moneyKinds.map(\.rawValue)
        let money = kinds.map { "sum(f.mo_\($0))" } + kinds.map { "sum(f.mf_\($0))" }
            + ["tool_estimate", "visualizer_estimate", "visualizer_equivalent", "unattributed_equivalent", "ppue", "ppu"].map { "sum(f.\($0))" }
        let keys = Self.groupings.map(engine.expression(for:))
        let columns = keys + ["min(f.t_min)", "max(f.t_max)"] + counts + evidence + money
        let positions = keys.indices.map { "\($0 + 1)" }.joined(separator: ", ")
        // Largest first, so a full cube leaves out the smallest combinations.
        let sql = "\(with.sql)SELECT \(columns.joined(separator: ", ")) FROM \(with.source) f \(predicates.sql) "
            + "GROUP BY \(positions) ORDER BY \(keys.count + 3) DESC, \(positions);"
        try store.withStatement(sql) { statement in
            try store.bindAll(statement, with.bindings + predicates.bindings)
            while try store.stepRow(statement) {
                var index = Int32(0)
                func number() -> Int64 { defer { index += 1 }; return store.columnInt64(statement, index) ?? 0 }
                let names = keys.indices.map { store.columnText(statement, Int32($0)) }
                // Match before the session cap: a rare model can have just
                // one tiny session in a very large period.
                guard chart?.accepts(names) != false else { continue }
                let first = store.columnInt64(statement, Int32(keys.count)), last = store.columnInt64(statement, Int32(keys.count + 1))
                index = Int32(keys.count + 2)
                var amount = UsageDrilldownAmount()
                for slot in counts.indices { amount.counts[slot] = number() }
                for slot in evidence.indices { amount.evidence[slot] = number() }
                for slot in money.indices { amount.money[slot] = number() }
                cube.add(names, amount: amount, first: first, last: last)
            }
        }
    }

    /// Merges the parts of a long range by their values.
    private struct Cube {
        struct Key: Hashable { var ids: SIMD8<Int32>; var billing: BillingClass; var isUnlisted: Bool }
        let maximumCells: Int
        let combinePrivateNames: Bool
        var values = [[String?]](repeating: [nil], count: UsageDrilldownUsage.sessionSlot + 1)
        var ids = [[String: Int32]](repeating: [:], count: UsageDrilldownUsage.sessionSlot + 1)
        var index: [Key: Int] = [:]
        var cells: [UsageDrilldownUsage.Cell] = []
        var listed: Set<String> = []

        init(maximumCells: Int, combinePrivateNames: Bool) {
            self.maximumCells = maximumCells
            self.combinePrivateNames = combinePrivateNames
        }

        mutating func id(_ value: String?, slot: Int) -> Int32 {
            guard let value, !value.isEmpty else { return 0 }
            if let known = ids[slot][value] { return known }
            if combinePrivateNames, value != UsageHistoryDocument.otherMachineFold {
                let dimension = UsageDrilldownUsage.dimensions[slot]
                if (dimension == .profile && PeerUsageExchange.isOpaque(value))
                    || (dimension == .project && UsageHistoryDocument.isPrivateProject(value)) {
                    let shared = id(UsageHistoryDocument.otherMachineFold, slot: slot)
                    ids[slot][value] = shared
                    return shared
                }
            }
            let new = Int32(values[slot].count)
            values[slot].append(value)
            ids[slot][value] = new
            return new
        }

        mutating func add(_ names: [String?], amount: UsageDrilldownAmount, first: Int64?, last: Int64?) {
            var key = Key(ids: .init(), billing: names.last.flatMap { $0 }.flatMap(BillingClass.init) ?? .unknown, isUnlisted: false)
            for slot in 0..<UsageDrilldownUsage.sessionSlot { key.ids[slot] = id(names[slot], slot: slot) }
            // A session already listed stays whole; only new ones are left out.
            let session = names[UsageDrilldownUsage.sessionSlot] ?? ""
            if cells.count < maximumCells || session.isEmpty || listed.contains(session) {
                listed.insert(session)
                key.ids[UsageDrilldownUsage.sessionSlot] = id(session, slot: UsageDrilldownUsage.sessionSlot)
                key.ids[UsageDrilldownUsage.parentSlot] = id(names[UsageDrilldownUsage.parentSlot], slot: UsageDrilldownUsage.sessionSlot)
            } else {
                key.isUnlisted = true
            }
            if let known = index[key] {
                cells[known].amount += amount
                if let first { cells[known].firstMs = min(cells[known].firstMs ?? first, first) }
                if let last { cells[known].lastMs = max(cells[known].lastMs ?? last, last) }
            } else {
                index[key] = cells.count
                cells.append(.init(ids: key.ids, billing: key.billing, isUnlisted: key.isUnlisted, amount: amount, firstMs: first, lastMs: last))
            }
        }

        func finish(from: String, to: String, machines: UsageLedgerMachineImport.ImportedMachines) -> UsageDrilldownUsage {
            .init(cells: cells.sorted { $0.ids[UsageDrilldownUsage.sessionSlot] < $1.ids[UsageDrilldownUsage.sessionSlot] },
                  values: values + [values[UsageDrilldownUsage.sessionSlot]], fromDay: from, toDay: to, importedMachines: machines)
        }
    }
}
