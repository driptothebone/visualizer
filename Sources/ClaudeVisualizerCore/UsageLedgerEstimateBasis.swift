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
/// On the first writable open under a new price list, each estimate that this
/// installation's own lanes stored under another snapshot is checked for its
/// (snapshot, pricing lane, model, day). Another installation's facts (copied
/// ledgers, the live link, another computer's backup) are never touched; they
/// keep that computer's numbers (issue #9).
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
/// ingest. Each hour row of a corrected key and day is repriced on its own
/// counts by the same verify-or-drop; whatever the day and its hours then
/// differ by is shown as not placed by hour.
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

        /// PR #7 lead plan: one hour row of a corrected (key, day), repriced on
        /// its OWN counts, never apportioned. Its stored estimate must
        /// reproduce under the old row (`oldSnapshots` holds exactly the one
        /// list its day facts were priced under); then it is the current-row
        /// amount. An hour already at the current amount keeps it. Anything
        /// else is unknown: 0, so it shows as not placed by hour.
        func hourEstimate(_ formula: Formula, _ hour: Stored, oldSnapshots: Set<String>, tolerance: Int64) -> Int64 {
            guard let amount = hour.estimate else { return 0 }
            let fresh = freshEstimate(formula, hour) ?? 0
            if oldSnapshots.count == 1, let snapshotID = oldSnapshots.first,
               let lane = Self.pricingLane(formula, hour),
               let old = snapshot(snapshotID)?.entry(provider: lane, model: hour.model, on: hour.date),
               let replayed = Self.estimate(formula, hour, row: old), abs(replayed - amount) <= tolerance {
                return fresh
            }
            return abs(fresh - amount) <= tolerance ? amount : 0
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
        /// Local facts (or one key's hours on one day) that could not be
        /// resolved: an unreadable row, or a rewrite that failed. Left exactly
        /// as stored and counted here; never a failed round.
        var unresolved = 0
        /// Hour rows repriced on their own counts, and hour rows whose
        /// estimate became unknown (no longer placed by hour).
        var hoursRepriced = 0
        var hoursUnplaced = 0
        var skipped = false
        /// The pass could not run at all (the open still succeeds, and the
        /// next writable open tries again).
        var failed = false
    }

    /// Corrects THIS installation's own stored estimates for a price-list
    /// change, once per price list (`UsageLedgerEstimateBasis`). Only facts
    /// written by the local installation's lanes are candidates. Another
    /// installation's facts (a copied ledger, the live link, another
    /// computer's backup) are never read here: they keep that computer's
    /// numbers, like a live peer's (issue #9). One fact never aborts the
    /// round: each is corrected in its own savepoint, and one that cannot be
    /// is left as stored and counted. Everything, including the gate, commits
    /// in ONE transaction. A read-only store never gets here.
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
            var days: [String: EstimateHourDay] = [:]
            if let local = try metadataValue(forKey: Self.localInstallationKey) {
                var after: Int64 = 0
                while true {
                    let page = try estimateCandidates(installationID: local, excluding: current.snapshotID,
                                                      after: after, limit: 2_000)
                    guard let last = page.last else { break }
                    after = last.factID
                    for candidate in page {
                        result.checked += 1
                        guard let fact = candidate.fact else {
                            result.unresolved += 1
                            continue
                        }
                        guard !resolver.isSettled(UsageLedgerEstimateBasis.Stored(fact: fact)),
                              let formula = UsageLedgerEstimateBasis.formula(measurementSource: fact.measurementSource)
                        else { continue }
                        let outcome: EstimateOutcome
                        do {
                            outcome = try inTransaction {
                                try correctEstimate(fact, factID: candidate.factID, resolver: resolver)
                            }
                        } catch {
                            outcome = .unresolved
                        }
                        switch outcome {
                        case .kept: break
                        case .repriced: result.repriced += 1
                        case .dropped: result.dropped += 1
                        case .unresolved: result.unresolved += 1
                        }
                        guard fact.periodGrain == .day, let day = fact.dayKey,
                              UsageLedgerHourly.measurementSources.contains(fact.measurementSource) else { continue }
                        let key = [fact.measurementSource, fact.harness.rawValue, fact.provider, fact.model,
                                   fact.billingClass.rawValue, day].joined(separator: "\u{1f}")
                        var entry = days[key] ?? EstimateHourDay(fact: fact, day: day, formula: formula)
                        // An unresolved fact leaves the old list unproven for
                        // these hours: they keep only an amount that is
                        // already current.
                        entry.snapshots.insert(outcome == .unresolved ? "" : (fact.pricingSnapshotID ?? ""))
                        entry.tolerance += UsageLedgerEstimateBasis.tolerance(formula, fact.counts) + 1
                        entry.changed = entry.changed || outcome != .kept
                        days[key] = entry
                    }
                }
            }
            if !days.isEmpty, try hourlyTablesExist() {
                for key in days.keys.sorted() {
                    guard let entry = days[key], entry.changed else { continue }
                    do {
                        let hours = try inTransaction { try repriceHours(entry, resolver: resolver) }
                        result.hoursRepriced += hours.repriced
                        result.hoursUnplaced += hours.unplaced
                    } catch {
                        result.unresolved += 1
                    }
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

    private enum EstimateOutcome: Equatable {
        case kept, repriced, dropped, unresolved
    }

    /// One (hour key, day) whose day facts were checked; its hours follow.
    private struct EstimateHourDay {
        let fact: UsageLedgerFact
        let day: String
        let formula: UsageLedgerEstimateBasis.Formula
        var snapshots: Set<String> = []
        /// The rounding the facts' reads and ticks may leave in any hour.
        var tolerance: Int64 = 0
        var changed = false
    }

    /// One local fact's verify-or-drop, inside the caller's savepoint.
    private func correctEstimate(_ stored: UsageLedgerFact, factID: Int64,
                                 resolver: UsageLedgerEstimateBasis.Resolver) throws -> EstimateOutcome {
        var fact = stored
        fact.money = try money(factID: factID)
        let corrected = resolver.corrected(fact)
        guard corrected != fact else { return .kept }
        var replacement = corrected
        replacement.sourceRevision = fact.sourceRevision + 1
        try replacement.validate()
        guard try applyFactsInOpenTransaction([replacement]) == [.replaced] else {
            throw UsageLedgerError.invalidArgument("stored estimate could not be replaced")
        }
        return replacement.pricingSnapshotID == nil ? .dropped : .repriced
    }

    /// One page of the local installation's facts carrying another price
    /// list's estimate, money not yet read. A row this build cannot read back
    /// exactly is nil (left alone, counted), but still pages past.
    private func estimateCandidates(installationID: String, excluding snapshotID: String, after: Int64, limit: Int)
        throws -> [(factID: Int64, fact: UsageLedgerFact?)] {
        try withStatement(
            "SELECT fact_id, installation_id, measurement_source, source_event_id, source_revision, period_grain, "
                + "day_key, week_key, harness, profile_id, project_id, parent_session_id, child_session_id, provider, "
                + "model, billing_class, quality, total_tokens, input_tokens, cache_read_tokens, cache_write_tokens, "
                + "output_tokens, reasoning_tokens, api_call_count, tool_call_count, active_milliseconds, "
                + "source_at_ms, observed_at_ms, pricing_snapshot_id FROM usage_fact "
                + "WHERE installation_id = ? AND pricing_snapshot_id IS NOT NULL AND pricing_snapshot_id <> ? "
                + "AND fact_id > ? ORDER BY fact_id LIMIT ?;"
        ) { statement -> [(factID: Int64, fact: UsageLedgerFact?)] in
            try self.bind(statement, 1, installationID)
            try self.bind(statement, 2, snapshotID)
            try self.bindInt64(statement, 3, after)
            try self.bindInt64(statement, 4, Int64(limit))
            var page: [(factID: Int64, fact: UsageLedgerFact?)] = []
            while try self.stepRow(statement) {
                guard let factID = self.columnInt64(statement, 0) else { continue }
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
                    page.append((factID, nil))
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

    /// The hour rows of `entry`'s key on its day, each repriced on its OWN
    /// counts (`Resolver.hourEstimate`); never apportioned by weight. Only the
    /// estimate and the figures derived from it change. An hour that holds
    /// other money for the key, or that straddles the accounting day (a
    /// half-hour zone), cannot be repriced from its counts alone: its money
    /// is unplaced (0). Counts never change. Whatever the corrected day facts
    /// and their hours differ by shows as "Hour not recorded".
    private func repriceHours(_ entry: EstimateHourDay, resolver: UsageLedgerEstimateBasis.Resolver)
        throws -> (repriced: Int, unplaced: Int) {
        let fact = entry.fact
        guard let start = AccountingCalendar.date(fromDayKey: entry.day),
              let nextDay = AccountingCalendar.dayKey(entry.day, shiftedByDays: 1),
              let end = AccountingCalendar.date(fromDayKey: nextDay) else { return (0, 0) }
        let startMs = Int64((start.timeIntervalSince1970 * 1000).rounded())
        let endMs = Int64((end.timeIntervalSince1970 * 1000).rounded())
        typealias HourRow = (hour: Int64, keyID: Int64, figures: UsageLedgerHourly.Figures)
        let rows = try withStatement(
            "SELECT h.hour, h.key_id, h.total_tokens, h.input_tokens, h.cache_read_tokens, h.cache_write_tokens, "
                + "h.output_tokens, h.api_calls, h.actual_micros, h.estimated_micros, h.subscription_micros, "
                + "h.reported_micros, h.api_price_micros, h.pay_per_use_micros, h.pay_per_use_estimated_micros "
                + "FROM usage_hour h JOIN usage_hour_key k ON k.key_id = h.key_id WHERE k.installation_id = ? "
                + "AND k.measurement_source = ? AND k.harness = ? AND k.provider = ? AND k.model = ? "
                + "AND k.billing_class = ? AND h.hour BETWEEN ? AND ? ORDER BY h.hour;"
        ) { statement -> [HourRow] in
            try self.bindAll(statement, [
                .text(fact.installationID), .text(fact.measurementSource), .text(fact.harness.rawValue),
                .text(fact.provider), .text(fact.model), .text(fact.billingClass.rawValue),
                .int64(UsageLedgerHourly.utcHour(ms: startMs)), .int64(UsageLedgerHourly.utcHour(ms: endMs - 1)),
            ])
            var rows: [HourRow] = []
            while try self.stepRow(statement) {
                guard let hour = self.columnInt64(statement, 0), let keyID = self.columnInt64(statement, 1) else { continue }
                let columns = (2..<15).map { self.columnInt64(statement, Int32($0)) ?? 0 }
                rows.append((hour, keyID, UsageLedgerHourly.Figures(columns: columns)))
            }
            return rows
        }
        let kind = UsageRouteMoney.estimateKind(billingClass: fact.billingClass)
        func moneyFigures(_ amount: Int64) throws -> UsageLedgerHourly.Figures {
            guard amount > 0 else { return UsageLedgerHourly.Figures() }
            return UsageLedgerHourly.Figures(counts: nil, money: [UsageLedgerMoneyAmount(kind: kind, amount: try MicroUSD(amount))],
                                             billing: fact.billingClass)
        }
        var counted = (repriced: 0, unplaced: 0)
        for row in rows {
            let figures = row.figures
            let amount = kind == .subscriptionAPIEquivalent ? figures.subscription : figures.estimated
            guard amount > 0 else { continue }
            let own = try moneyFigures(amount)
            let pure = Array(own.columns[6...]) == Array(figures.columns[6...])
            let inside = row.hour * 3_600_000 >= startMs && (row.hour + 1) * 3_600_000 <= endMs
            var fresh: Int64 = 0
            if pure, inside {
                let counts = UsageLedgerCounts(totalTokens: figures.tokens, inputTokens: figures.input,
                                               cacheReadTokens: figures.cacheRead, cacheWriteTokens: figures.cacheWrite,
                                               outputTokens: figures.output, apiCallCount: figures.calls)
                let hour = UsageLedgerEstimateBasis.Stored(
                    measurementSource: fact.measurementSource, provider: fact.provider, model: fact.model,
                    billingClass: fact.billingClass, date: .day(entry.day), counts: counts,
                    money: [UsageLedgerMoneyAmount(kind: kind, amount: try MicroUSD(amount))], pricingSnapshotID: nil
                )
                fresh = resolver.hourEstimate(entry.formula, hour, oldSnapshots: entry.snapshots,
                                              tolerance: entry.tolerance)
            }
            guard fresh != amount else { continue }
            let money: [UsageLedgerBinding] = try moneyFigures(fresh).columns[6...].map { .int64($0) }
            try withStatement(
                "UPDATE usage_hour SET actual_micros = ?, estimated_micros = ?, subscription_micros = ?, "
                    + "reported_micros = ?, api_price_micros = ?, pay_per_use_micros = ?, "
                    + "pay_per_use_estimated_micros = ? WHERE hour = ? AND key_id = ?;"
            ) { statement in
                try self.bindAll(statement, money + [.int64(row.hour), .int64(row.keyID)])
                try self.stepToCompletion(statement)
            }
            if fresh > 0 { counted.repriced += 1 } else { counted.unplaced += 1 }
        }
        return counted
    }
}
