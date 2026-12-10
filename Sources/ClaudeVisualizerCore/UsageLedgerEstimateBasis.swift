import Foundation
import SQLite3

/// #6: the Visualizer's OWN stored list-price estimate after a price-list
/// change.
///
/// Every lane that stores its own estimate stamps it with the pricing snapshot
/// it was priced under (`pricing_snapshot_id`); a source-reported amount never
/// carries one. The read path prefers any stored amount, and the lanes keep
/// what they stored: Claude Code and Codex day facts accrue their estimate as a
/// running sum read by read, Hermes recomputes a day only on its next tick, and
/// OpenCode message facts are written once. Without this, a price change never
/// reached a day that was already stored (GPT-5.6 Sol after its promotion,
/// `claude-mythos-5-2` after it got its own row).
///
/// On the first writable open under a new price list, each stored estimate
/// whose snapshot is not the current one is checked for its
/// (snapshot, pricing lane, model, day):
///
/// - The row it was priced under is rebuilt from that snapshot's persisted
///   rows and compared with the current row on every priced field. Equal: the
///   fact is left exactly as stored (no rewrite).
/// - Different: the lane's own formula, run on the stored counts under the OLD
///   row, must reproduce the stored amount (within the lane's per-read
///   rounding). Then the same usage is priced under the CURRENT row, which is
///   what a fresh import writes.
/// - Not reproducible (a Codex day with a >272K request, whose long-context
///   share is per request and not stored; a day priced under two lists; a
///   snapshot this ledger does not hold): the estimate is DROPPED, so the read
///   path's existing state applies (`requestTierMissing` with its flagged
///   published-base estimate, or the current list price). Unknown stays
///   unknown; the app never shows a guessed split as a confident number.
///
/// Source-reported money (no snapshot id) is never touched, including zero.
/// Counts and cursors never change; a rewrite is a normal fact replacement at
/// revision + 1, so digests, rollups and peer publication follow as for any
/// ingest, and the hourly table keeps adding up to the day facts.
public enum UsageLedgerEstimateBasis {
    /// The snapshot id the stored estimates were last reconciled against.
    static let metadataKey = "estimate_basis"

    /// How a lane prices its own estimate.
    enum Formula: Equatable {
        /// `CLILedgerPlanner.apiEquivalent`, summed read by read.
        case transcript(CLILedgerLane)
        /// `UsageRouteMoney.estimate`, one pricing of the whole fact.
        case route
    }

    /// The formula of every measurement source that stores its own estimate;
    /// nil for any other source, which is never touched.
    static func formula(measurementSource: String) -> Formula? {
        switch measurementSource {
        case CLILedgerMeasurementSource.claudeCode, MachineHistoryMeasurementSource.claudeStatsCache,
             MachineHistoryMeasurementSource.claudeDesktopAgentMode:
            return .transcript(.claudeCode)
        case CLILedgerMeasurementSource.codexCLI:
            return .transcript(.codexCLI)
        case HermesLedgerMeasurementSource.sessionModelUsage, HermesLedgerMeasurementSource.sessions,
             OpenCodeLedgerMeasurementSource.messageUsage:
            return .route
        default:
            return nil
        }
    }

    /// One stored fact, as far as its estimate is concerned.
    struct Stored {
        var measurementSource: String
        var provider: String
        var model: String
        var billingClass: BillingClass
        var date: UsagePricingDate
        var counts: UsageLedgerCounts
        var money: [UsageLedgerMoneyAmount]
        var pricingSnapshotID: String?

        init(fact: UsageLedgerFact) {
            measurementSource = fact.measurementSource
            provider = fact.provider
            model = fact.model
            billingClass = fact.billingClass
            date = .fact(fact)
            counts = fact.counts
            money = fact.money
            pricingSnapshotID = fact.pricingSnapshotID
        }

        init(measurementSource: String, provider: String, model: String, billingClass: BillingClass,
             date: UsagePricingDate, counts: UsageLedgerCounts, money: [UsageLedgerMoneyAmount],
             pricingSnapshotID: String?) {
            self.measurementSource = measurementSource
            self.provider = provider
            self.model = model
            self.billingClass = billingClass
            self.date = date
            self.counts = counts
            self.money = money
            self.pricingSnapshotID = pricingSnapshotID
        }

        /// The kind the lanes write their own estimate as.
        var estimateKind: MoneyKind { UsageRouteMoney.estimateKind(billingClass: billingClass) }
        var estimate: Int64? { money.first { $0.kind == estimateKind }?.amount.value }
    }

    enum Verdict: Equatable {
        /// Leave the fact as stored: not the app's estimate, written under the
        /// current list, its row is unchanged, or repricing changes nothing.
        case keep
        /// The stored estimate reproduces under its own row; this is the same
        /// usage under the current row (nil: unpriced under the current list).
        case repriced(Int64?)
        /// Stale and not reproducible from the stored counts: drop it.
        case unknown
    }

    /// Answers verdicts against one current price list, reading old price
    /// lists from the ledger once each. Not thread-safe: one per round.
    public final class Resolver {
        let current: UsageLedgerPricingSnapshot
        private let loadSnapshot: (String) throws -> UsageLedgerPricingSnapshot?
        private var snapshots: [String: UsageLedgerPricingSnapshot?] = [:]
        private var unchanged: [String: Bool] = [:]

        init(current: UsageLedgerPricingSnapshot,
             loadSnapshot: @escaping (String) throws -> UsageLedgerPricingSnapshot? = { _ in nil }) {
            self.current = current
            self.loadSnapshot = loadSnapshot
        }

        public convenience init(store: UsageLedgerStore, current: UsageLedgerPricingSnapshot = PricingProvenance.current) {
            self.init(current: current) { [unowned store] in try store.persistedPricingSnapshot(id: $0) }
        }

        /// The pricing lane `stored` is looked up in, as its lane priced it.
        static func pricingLane(_ formula: Formula, _ stored: Stored) -> String? {
            switch formula {
            case .transcript(let lane):
                return lane.pricingProvider
            case .route:
                return UsageRouteMoney.pricingLane(route: route(stored), model: stored.model)
            }
        }

        /// The read path's route reconstruction (`UsagePricingResolution`): a
        /// stored route id classifies to itself; the stored class decides.
        static func route(_ stored: Stored) -> UsageBillingRoute {
            let classified = UsageBillingRouteRules.route(provider: stored.provider, baseURL: nil)
            return UsageBillingRoute(billingClass: stored.billingClass, providerID: classified.providerID,
                                     pricingLane: classified.pricingLane)
        }

        /// True when `stored` needs no check at all: no estimate of the app's,
        /// the current list's, a lane that stores none, or a row whose priced
        /// fields are the same today. Money is not needed to answer it.
        func isSettled(_ stored: Stored) -> Bool {
            guard let snapshotID = stored.pricingSnapshotID, snapshotID != current.snapshotID,
                  let formula = UsageLedgerEstimateBasis.formula(measurementSource: stored.measurementSource) else {
                return true
            }
            guard let lane = Self.pricingLane(formula, stored) else { return false }
            let key = [snapshotID, lane, stored.model.lowercased(), "\(stored.date)"].joined(separator: "\u{1f}")
            if let memo = unchanged[key] { return memo }
            let old = snapshot(snapshotID)?.entry(provider: lane, model: stored.model, on: stored.date)
            let now = current.entry(provider: lane, model: stored.model, on: stored.date)
            let same = old.flatMap { old in now.map { UsageLedgerEstimateBasis.samePricing(old, $0) } } ?? false
            unchanged[key] = same
            return same
        }

        func verdict(_ stored: Stored) -> Verdict {
            guard !isSettled(stored), let snapshotID = stored.pricingSnapshotID,
                  let formula = UsageLedgerEstimateBasis.formula(measurementSource: stored.measurementSource) else {
                return .keep
            }
            guard let lane = Self.pricingLane(formula, stored),
                  let old = snapshot(snapshotID)?.entry(provider: lane, model: stored.model, on: stored.date),
                  let amount = stored.estimate,
                  let replayed = Self.estimate(formula, stored, row: old),
                  abs(replayed - amount) <= UsageLedgerEstimateBasis.tolerance(formula, stored.counts) else {
                return .unknown
            }
            let fresh = freshEstimate(formula, stored)
            return fresh == amount ? .keep : .repriced(fresh)
        }

        /// What the lane writes for these counts today.
        func freshEstimate(_ formula: Formula, _ stored: Stored) -> Int64? {
            switch formula {
            case .transcript(let lane):
                return CLILedgerPlanner.apiEquivalent(lane: lane, model: stored.model,
                                                      delta: UsageLedgerEstimateBasis.delta(stored.counts),
                                                      pricing: current, on: stored.date)?.value
            case .route:
                return UsageRouteMoney.estimate(route: Self.route(stored), model: stored.model, counts: stored.counts,
                                                snapshot: current, on: stored.date)?.amount.value
            }
        }

        /// The lane's arithmetic under one given row.
        static func estimate(_ formula: Formula, _ stored: Stored, row: UsageLedgerPricingRow) -> Int64? {
            switch formula {
            case .transcript(let lane):
                guard stored.model != CLILedgerDimensions.unspecifiedModel else { return nil }
                return CLILedgerPlanner.apiEquivalent(lane: lane, delta: UsageLedgerEstimateBasis.delta(stored.counts),
                                                      row: row)?.value
            case .route:
                return UsageRouteMoney.estimate(row: row, counts: stored.counts, kind: stored.estimateKind)?.amount.value
            }
        }

        private func snapshot(_ id: String) -> UsageLedgerPricingSnapshot? {
            if id == current.snapshotID { return current }
            if let memo = snapshots[id] { return memo }
            let loaded = (try? loadSnapshot(id)) ?? nil
            snapshots[id] = loaded
            return loaded
        }

        /// `fact` with its own estimate corrected (revision unchanged), or
        /// `fact` itself when it stays as stored.
        func corrected(_ fact: UsageLedgerFact) -> UsageLedgerFact {
            let stored = Stored(fact: fact)
            let verdict = verdict(stored)
            guard verdict != .keep else { return fact }
            var copy = fact
            copy.money = fact.money.filter { $0.kind != stored.estimateKind }
            copy.pricingSnapshotID = nil
            if case .repriced(let amount?) = verdict, amount > 0, let micro = try? MicroUSD(amount) {
                copy.money.append(UsageLedgerMoneyAmount(kind: stored.estimateKind, amount: micro))
                copy.money.sort { $0.kind.rawValue < $1.kind.rawValue }
                copy.pricingSnapshotID = current.snapshotID
            }
            return copy
        }

        /// The stored part a transcript lane's next read adds onto, under the
        /// current list: nil when it is unknown (the day stays without an
        /// estimate). A stored fact with no estimate counts as zero only when
        /// its counts price to (almost) nothing today: no tokens, an unpriced
        /// model, or a sub-micro-dollar day; otherwise its estimate was
        /// dropped as unknown.
        func storedTranscriptEstimate(_ stored: UsageLedgerStoredFactState, lane: CLILedgerLane,
                                      model: String, dayKey: String) -> Int64? {
            let amount = stored.money.first { $0.kind == .subscriptionAPIEquivalent }?.amount.value
            guard let snapshotID = stored.pricingSnapshotID else {
                if let amount { return amount }
                let whole = CLILedgerPlanner.apiEquivalent(lane: lane, model: model,
                                                           delta: UsageLedgerEstimateBasis.delta(stored.counts),
                                                           pricing: current, on: .day(dayKey))?.value ?? 0
                return whole <= UsageLedgerEstimateBasis.tolerance(.transcript(lane), stored.counts) ? 0 : nil
            }
            guard snapshotID != current.snapshotID else { return amount ?? 0 }
            let view = Stored(measurementSource: lane.measurementSource, provider: lane.provider, model: model,
                              billingClass: .subscriptionIncluded, date: .day(dayKey), counts: stored.counts,
                              money: stored.money, pricingSnapshotID: snapshotID)
            switch verdict(view) {
            case .keep: return amount ?? 0
            case .repriced(let fresh): return fresh ?? 0
            case .unknown: return nil
            }
        }
    }

    /// The priced fields of two rows are the same (rates, the long-context
    /// tier, and whether either is a lane's catch-all, which some lanes never
    /// price with).
    static func samePricing(_ lhs: UsageLedgerPricingRow, _ rhs: UsageLedgerPricingRow) -> Bool {
        lhs.inputRate == rhs.inputRate && lhs.outputRate == rhs.outputRate
            && lhs.cacheReadRate == rhs.cacheReadRate && lhs.cacheWriteRate == rhs.cacheWriteRate
            && lhs.longContextThresholdTokens == rhs.longContextThresholdTokens
            && lhs.longContextInputMultiplierMicroUnits == rhs.longContextInputMultiplierMicroUnits
            && lhs.longContextOutputMultiplierMicroUnits == rhs.longContextOutputMultiplierMicroUnits
            && (lhs.entryID == PricingProvenance.fallbackEntryID(provider: lhs.provider))
                == (rhs.entryID == PricingProvenance.fallbackEntryID(provider: rhs.provider))
    }

    /// How far a reproduced estimate may sit from the stored one. A transcript
    /// lane rounds once per read (half a micro-dollar at most): a Codex call is
    /// read once; a Claude Code response can grow over its content lines
    /// (thinking, text, one per tool use), each possibly in its own read.
    /// A route estimate prices the whole fact once, exactly.
    static func tolerance(_ formula: Formula, _ counts: UsageLedgerCounts) -> Int64 {
        let calls = max(0, counts.apiCallCount ?? 0)
        switch formula {
        case .transcript(.codexCLI): return calls + 1
        case .transcript(.claudeCode): return 2 * calls + max(0, counts.toolCallCount ?? 0) + 1
        case .route: return 0
        }
    }

    /// A transcript lane's stored counts as one bucket delta, with no
    /// long-context share (it is per request and never stored).
    static func delta(_ counts: UsageLedgerCounts) -> CLILedgerBucketDelta {
        var delta = CLILedgerBucketDelta()
        delta.input = max(0, counts.inputTokens ?? 0)
        delta.cacheRead = max(0, counts.cacheReadTokens ?? 0)
        delta.cacheWrite = max(0, counts.cacheWriteTokens ?? 0)
        delta.output = max(0, counts.outputTokens ?? 0)
        delta.apiCalls = max(0, counts.apiCallCount ?? 0)
        return delta
    }
}

// MARK: - The once-per-price-list pass

extension UsageLedgerStore {
    /// What one reconciliation did (diagnostics and tests).
    struct EstimateReconciliation: Equatable {
        var checked = 0
        var repriced = 0
        var dropped = 0
        var skipped = false
    }

    /// Corrects the app's own stored estimates for a price-list change, once
    /// per price list (`UsageLedgerEstimateBasis`). Everything, including the
    /// gate, commits in ONE transaction: a crash leaves all or nothing, and the
    /// next writable open retries. A read-only store never gets here.
    @discardableResult
    func reconcileStoredEstimates(
        current: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) throws -> EstimateReconciliation {
        try requireWritable()
        var result = EstimateReconciliation()
        if try metadataValue(forKey: UsageLedgerEstimateBasis.metadataKey) == current.snapshotID {
            result.skipped = true
            return result
        }
        let resolver = UsageLedgerEstimateBasis.Resolver(store: self, current: current)
        try inTransaction {
            var after: Int64 = 0
            while true {
                let page = try estimateCandidates(excluding: current.snapshotID, after: after, limit: 2_000)
                guard let last = page.last else { break }
                after = last.factID
                for candidate in page {
                    result.checked += 1
                    var fact = candidate.fact
                    guard !resolver.isSettled(UsageLedgerEstimateBasis.Stored(fact: fact)) else { continue }
                    fact.money = try money(factID: candidate.factID)
                    let corrected = resolver.corrected(fact)
                    guard corrected != fact else { continue }
                    var replacement = corrected
                    replacement.sourceRevision = fact.sourceRevision + 1
                    try replacement.validate()
                    let outcome = try applyFactsInOpenTransaction([replacement])
                    guard outcome == [.replaced] else {
                        throw UsageLedgerError.invalidArgument("stored estimate could not be replaced")
                    }
                    let growth = UsageLedgerHourly.Figures(counts: nil, money: replacement.money, billing: fact.billingClass)
                        - UsageLedgerHourly.Figures(counts: nil, money: fact.money, billing: fact.billingClass)
                    try moveHourMoney(of: replacement, by: growth)
                    if replacement.pricingSnapshotID == nil { result.dropped += 1 } else { result.repriced += 1 }
                }
            }
            try withStatement("INSERT OR REPLACE INTO ledger_metadata (key, value) VALUES (?, ?);") { statement in
                try self.bind(statement, 1, UsageLedgerEstimateBasis.metadataKey)
                try self.bind(statement, 2, current.snapshotID)
                try self.stepToCompletion(statement)
            }
        }
        return result
    }

    /// One page of facts carrying another price list's estimate, money not
    /// yet read.
    private func estimateCandidates(excluding snapshotID: String, after: Int64, limit: Int)
        throws -> [(factID: Int64, fact: UsageLedgerFact)] {
        try withStatement(
            "SELECT fact_id, installation_id, measurement_source, source_event_id, source_revision, period_grain, "
                + "day_key, week_key, harness, profile_id, project_id, parent_session_id, child_session_id, provider, "
                + "model, billing_class, quality, total_tokens, input_tokens, cache_read_tokens, cache_write_tokens, "
                + "output_tokens, reasoning_tokens, api_call_count, tool_call_count, active_milliseconds, "
                + "source_at_ms, observed_at_ms, pricing_snapshot_id FROM usage_fact "
                + "WHERE pricing_snapshot_id IS NOT NULL AND pricing_snapshot_id <> ? AND fact_id > ? "
                + "ORDER BY fact_id LIMIT ?;"
        ) { statement -> [(factID: Int64, fact: UsageLedgerFact)] in
            try self.bind(statement, 1, snapshotID)
            try self.bindInt64(statement, 2, after)
            try self.bindInt64(statement, 3, Int64(limit))
            var page: [(factID: Int64, fact: UsageLedgerFact)] = []
            while try self.stepRow(statement) {
                guard let factID = self.columnInt64(statement, 0) else { continue }
                // A row this build cannot read back exactly is left alone, but
                // still pages past.
                guard let installation = self.columnText(statement, 1),
                      let source = self.columnText(statement, 2),
                      let eventID = self.columnText(statement, 3),
                      let revision = self.columnInt64(statement, 4),
                      let grain = self.columnText(statement, 5).flatMap(UsageLedgerPeriodGrain.init(rawValue:)),
                      let harness = self.columnText(statement, 8).flatMap(UsageHarness.init(rawValue:)),
                      let provider = self.columnText(statement, 13),
                      let model = self.columnText(statement, 14),
                      let billing = self.columnText(statement, 15).flatMap(BillingClass.init(rawValue:)),
                      let quality = self.columnText(statement, 16).flatMap(MeasurementQuality.init(rawValue:)),
                      let sourceAt = self.columnInt64(statement, 26),
                      let observedAt = self.columnInt64(statement, 27) else {
                    page.append((factID, Self.unreadableCandidate))
                    continue
                }
                page.append((factID, UsageLedgerFact(
                    installationID: installation,
                    measurementSource: source,
                    sourceEventID: eventID,
                    sourceRevision: revision,
                    harness: harness,
                    profileID: self.columnText(statement, 9),
                    projectID: self.columnText(statement, 10),
                    parentSessionID: self.columnText(statement, 11),
                    childSessionID: self.columnText(statement, 12),
                    provider: provider,
                    model: model,
                    billingClass: billing,
                    quality: quality,
                    periodGrain: grain,
                    dayKey: self.columnText(statement, 6),
                    weekKey: self.columnText(statement, 7),
                    counts: UsageLedgerCounts(
                        totalTokens: self.columnInt64(statement, 17),
                        inputTokens: self.columnInt64(statement, 18),
                        cacheReadTokens: self.columnInt64(statement, 19),
                        cacheWriteTokens: self.columnInt64(statement, 20),
                        outputTokens: self.columnInt64(statement, 21),
                        reasoningTokens: self.columnInt64(statement, 22),
                        apiCallCount: self.columnInt64(statement, 23),
                        toolCallCount: self.columnInt64(statement, 24),
                        activeMilliseconds: self.columnInt64(statement, 25)
                    ),
                    money: [],
                    pricingSnapshotID: self.columnText(statement, 28),
                    sourceAtMs: sourceAt,
                    observedAtMs: observedAt
                )))
            }
            return page
        }
    }

    /// A placeholder that is always settled (no snapshot id): never rewritten.
    private static let unreadableCandidate = UsageLedgerFact(
        installationID: "-", measurementSource: "-", sourceEventID: "-", sourceRevision: 0, harness: .claudeCode,
        provider: "-", model: "-", billingClass: .unknown, quality: .lowerBound, periodGrain: .day, dayKey: nil,
        counts: UsageLedgerCounts(), money: [], pricingSnapshotID: nil, sourceAtMs: 0, observedAtMs: 0
    )

    private func money(factID: Int64) throws -> [UsageLedgerMoneyAmount] {
        try withStatement("SELECT kind, amount_micro_usd FROM usage_money WHERE fact_id = ? ORDER BY kind;") { statement in
            try self.bindInt64(statement, 1, factID)
            var rows: [UsageLedgerMoneyAmount] = []
            while try self.stepRow(statement) {
                guard let kind = self.columnText(statement, 0).flatMap(MoneyKind.init(rawValue:)),
                      let amount = self.columnInt64(statement, 1) else { continue }
                rows.append(UsageLedgerMoneyAmount(kind: kind, amount: try MicroUSD(amount)))
            }
            return rows
        }
    }

    /// Moves a day fact's money change into the hours of that day its key
    /// already holds, weighted by their stored money (else their tokens), so
    /// the hours keep adding up to the day facts. A day with no hour rows for
    /// the key (before hours were recorded, or a lane without hours) gets none.
    private func moveHourMoney(of fact: UsageLedgerFact, by growth: UsageLedgerHourly.Figures) throws {
        guard !growth.isZero, UsageLedgerHourly.measurementSources.contains(fact.measurementSource),
              fact.periodGrain == .day, let day = fact.dayKey,
              let start = AccountingCalendar.date(fromDayKey: day),
              let nextDay = AccountingCalendar.dayKey(day, shiftedByDays: 1),
              let end = AccountingCalendar.date(fromDayKey: nextDay),
              try hourlyTablesExist() else { return }
        let firstHour = UsageLedgerHourly.utcHour(ms: Int64((start.timeIntervalSince1970 * 1000).rounded()))
        let lastHour = UsageLedgerHourly.utcHour(ms: Int64((end.timeIntervalSince1970 * 1000).rounded()) - 1)
        let hours = try withStatement(
            "SELECT h.hour, h.api_price_micros, h.total_tokens FROM usage_hour h JOIN usage_hour_key k "
                + "ON k.key_id = h.key_id WHERE k.installation_id = ? AND k.measurement_source = ? AND k.harness = ? "
                + "AND k.provider = ? AND k.model = ? AND k.billing_class = ? AND h.hour BETWEEN ? AND ? ORDER BY h.hour;"
        ) { statement -> [(hour: Int64, money: Int64, tokens: Int64)] in
            try self.bindAll(statement, [
                .text(fact.installationID), .text(fact.measurementSource), .text(fact.harness.rawValue),
                .text(fact.provider), .text(fact.model), .text(fact.billingClass.rawValue),
                .int64(firstHour), .int64(lastHour),
            ])
            var rows: [(hour: Int64, money: Int64, tokens: Int64)] = []
            while try self.stepRow(statement) {
                guard let hour = self.columnInt64(statement, 0) else { continue }
                rows.append((hour, self.columnInt64(statement, 1) ?? 0, self.columnInt64(statement, 2) ?? 0))
            }
            return rows
        }
        guard !hours.isEmpty else { return }
        let weights = hours.contains { $0.money > 0 } ? hours.map(\.money) : hours.map(\.tokens)
        var columns = Array(repeating: [Int64](), count: hours.count)
        for total in growth.columns {
            let parts = UsageLedgerHourly.apportion(total, weights: weights)
            for index in hours.indices { columns[index].append(parts[index]) }
        }
        for (index, hour) in hours.enumerated() {
            let figures = UsageLedgerHourly.Figures(columns: columns[index])
            guard !figures.isZero else { continue }
            try addHourInOpenTransaction(fact, utcHour: hour.hour, figures: figures)
        }
    }
}
