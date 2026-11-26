import Foundation

/// Round 4 (owner, 2026-10-01): "it would be kind of cool if it doesn't add
/// that much data ... within a month what are the hours you were using it the
/// most ... It would be only starting now".
///
/// The day facts stay exactly as they are. Beside them, a SEPARATE compact
/// table records, from now on, how much each live delta of Claude Code, Codex
/// CLI and Hermes grew its day fact, by the hour it happened in:
///
/// - `usage_hour_key` is a small dictionary — one row per (installation,
///   measurement source, tool, provider, model, billing class);
/// - `usage_hour` holds one row per (UTC hour, key) with integer counters and
///   money, a `WITHOUT ROWID` table keyed by its primary key, so a row costs
///   a few dozen bytes. Kept indefinitely.
///
/// Every row is DERIVED from a day fact the same transaction writes: the
/// fact's growth (stored after minus stored before — counts and each money
/// figure) is placed in hours, and only when that fact actually advanced
/// (inserted or replaced). A replayed, stale or rejected fact adds nothing, so
/// an hour can never count a delta twice, and the hours of a day always add up
/// to what its day facts grew by while hours were being recorded.
///
/// Additive and outside the numbered migrations ON PURPOSE: the tables are
/// created idempotently on a writable open (`CREATE TABLE IF NOT EXISTS`) and
/// `user_version` stays 4, so an older Visualizer (a rollback) and the other
/// Mac's peer exchange — both refuse a NEWER schema version — keep opening and
/// trading this ledger; they simply ignore the two tables.
public enum UsageLedgerHourly {
    static let createStatements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS usage_hour_key (
            key_id INTEGER PRIMARY KEY,
            installation_id TEXT NOT NULL,
            measurement_source TEXT NOT NULL,
            harness TEXT NOT NULL,
            provider TEXT NOT NULL,
            model TEXT NOT NULL,
            billing_class TEXT NOT NULL,
            UNIQUE (installation_id, measurement_source, harness, provider, model, billing_class)
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS usage_hour (
            hour INTEGER NOT NULL CHECK (hour >= 0),
            key_id INTEGER NOT NULL REFERENCES usage_hour_key(key_id),
            total_tokens INTEGER NOT NULL DEFAULT 0,
            input_tokens INTEGER NOT NULL DEFAULT 0,
            cache_read_tokens INTEGER NOT NULL DEFAULT 0,
            cache_write_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0,
            api_calls INTEGER NOT NULL DEFAULT 0,
            actual_micros INTEGER NOT NULL DEFAULT 0,
            estimated_micros INTEGER NOT NULL DEFAULT 0,
            subscription_micros INTEGER NOT NULL DEFAULT 0,
            reported_micros INTEGER NOT NULL DEFAULT 0,
            api_price_micros INTEGER NOT NULL DEFAULT 0,
            pay_per_use_micros INTEGER NOT NULL DEFAULT 0,
            pay_per_use_estimated_micros INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (hour, key_id)
        ) WITHOUT ROWID;
        """,
    ]

    /// When this ledger began recording hours (ms), written once.
    public static let startedAtKey = "usage_hour_started_at_ms"

    /// The measurement sources whose live deltas are recorded by hour.
    public static let measurementSources: [String] = CLILedgerMeasurementSource.all + HermesLedgerMeasurementSource.all

    /// How a batch's facts are placed in hours.
    public enum Placement: Sendable {
        /// Not recorded by hour (imports, rebuilds, OpenCode — whose facts
        /// are already one message each).
        case none
        /// A fact's whole growth happened at its `sourceAtMs` (Hermes: each
        /// live tick accrues its day fact at the tick's instant).
        case atSourceInstant
        /// The reader measured where in time each fact's growth happened:
        /// per fact (keyed by `factKey`), the hours, each hour's counts and a
        /// weight for apportioning money (Claude Code / Codex CLI transcripts).
        case split([String: [Split]])
    }

    public struct Split: Equatable, Sendable {
        public let utcHour: Int64
        public let counts: UsageLedgerCounts
        /// The hour's share of the fact's money, by weight (its own list
        /// price, or its tokens); the shares are apportioned to sum exactly.
        public let weight: Int64

        public init(utcHour: Int64, counts: UsageLedgerCounts, weight: Int64) {
            self.utcHour = utcHour
            self.counts = counts
            self.weight = weight
        }
    }

    public static func factKey(measurementSource: String, sourceEventID: String) -> String {
        measurementSource + "\u{1f}" + sourceEventID
    }

    public static func utcHour(ms: Int64) -> Int64 { max(0, ms) / 3_600_000 }

    /// The counters and money of one fact (or of the growth between two
    /// states), in the history's vocabulary. Derived figures follow the
    /// history's per-fact rules (`UsageHistoryCollector.apiPriceByGroup`).
    public struct Figures: Equatable, Sendable {
        public var tokens: Int64 = 0
        public var input: Int64 = 0
        public var cacheRead: Int64 = 0
        public var cacheWrite: Int64 = 0
        public var output: Int64 = 0
        public var calls: Int64 = 0
        public var actual: Int64 = 0
        public var estimated: Int64 = 0
        public var subscription: Int64 = 0
        public var reported: Int64 = 0
        public var apiPrice: Int64 = 0
        public var payPerUse: Int64 = 0
        public var payPerUseEstimated: Int64 = 0

        public init() {}

        public init(counts: UsageLedgerCounts?, money: [UsageLedgerMoneyAmount], billing: BillingClass) {
            if let counts {
                let parts = [counts.inputTokens, counts.cacheReadTokens, counts.cacheWriteTokens, counts.outputTokens]
                    .reduce(Int64(0)) { $0 + ($1 ?? 0) }
                tokens = counts.totalTokens ?? parts
                input = counts.inputTokens ?? 0
                cacheRead = counts.cacheReadTokens ?? 0
                cacheWrite = counts.cacheWriteTokens ?? 0
                output = counts.outputTokens ?? 0
                calls = counts.apiCallCount ?? 0
            }
            func amount(_ kind: MoneyKind) -> Int64? { money.first { $0.kind == kind }?.amount.value }
            let actualAmount = amount(.actualAPI)
            let estimatedAmount = amount(.estimatedAPI)
            let subscriptionAmount = amount(.subscriptionAPIEquivalent)
            actual = actualAmount ?? 0
            estimated = estimatedAmount ?? 0
            subscription = subscriptionAmount ?? 0
            reported = amount(.sourceReportedUnknown) ?? 0
            apiPrice = actualAmount ?? estimatedAmount ?? subscriptionAmount ?? 0
            if billing == .meteredAPI {
                payPerUse = actualAmount ?? estimatedAmount ?? 0
                payPerUseEstimated = actualAmount == nil ? (estimatedAmount ?? 0) : 0
            }
        }

        var columns: [Int64] {
            [tokens, input, cacheRead, cacheWrite, output, calls, actual, estimated, subscription,
             reported, apiPrice, payPerUse, payPerUseEstimated]
        }

        init(columns: [Int64]) {
            (tokens, input, cacheRead, cacheWrite, output, calls) =
                (columns[0], columns[1], columns[2], columns[3], columns[4], columns[5])
            (actual, estimated, subscription, reported) = (columns[6], columns[7], columns[8], columns[9])
            (apiPrice, payPerUse, payPerUseEstimated) = (columns[10], columns[11], columns[12])
        }

        public static func - (lhs: Figures, rhs: Figures) -> Figures {
            Figures(columns: zip(lhs.columns, rhs.columns).map { $0 - $1 })
        }

        public static func + (lhs: Figures, rhs: Figures) -> Figures {
            Figures(columns: zip(lhs.columns, rhs.columns).map { $0 + $1 })
        }

        public var isZero: Bool { columns.allSatisfy { $0 == 0 } }
    }

    /// Splits `total` into integer parts proportional to `weights` that add
    /// up to `total` exactly (largest remainder; equal weights when all are 0).
    static func apportion(_ total: Int64, weights: [Int64]) -> [Int64] {
        guard !weights.isEmpty else { return [] }
        let positive = weights.map { max(0, $0) }
        let sum = positive.reduce(0, +)
        let effective = sum > 0 ? positive : Array(repeating: Int64(1), count: weights.count)
        let denominator = Double(effective.reduce(0, +))
        var parts = effective.map { Int64((Double(total) * Double($0) / denominator).rounded(.towardZero)) }
        var rest = total - parts.reduce(0, +)
        let order = effective.indices.sorted { effective[$0] != effective[$1] ? effective[$0] > effective[$1] : $0 < $1 }
        var index = 0
        while rest != 0 && !order.isEmpty {
            parts[order[index % order.count]] += rest > 0 ? 1 : -1
            rest += rest > 0 ? -1 : 1
            index += 1
        }
        return parts
    }

    /// The hourly rows one fact's growth produces.
    public static func rows(for fact: UsageLedgerFact, before: UsageLedgerStoredFactState?,
                     placement: Placement) -> [(utcHour: Int64, figures: Figures)] {
        let growth = Figures(counts: fact.counts, money: fact.money, billing: fact.billingClass)
            - Figures(counts: before?.counts, money: before?.money ?? [], billing: fact.billingClass)
        guard !growth.isZero else { return [] }
        switch placement {
        case .none:
            return []
        case .atSourceInstant:
            return [(utcHour(ms: fact.sourceAtMs), growth)]
        case .split(let byFact):
            guard let splits = byFact[factKey(measurementSource: fact.measurementSource,
                                              sourceEventID: fact.sourceEventID)], !splits.isEmpty else {
                return []
            }
            // Counts are the reader's own per-hour measurement; every column
            // is then apportioned so the hours add up to the fact's growth
            // EXACTLY (money by the hours' weights, counts by their counts).
            let measured = splits.map { Figures(counts: $0.counts, money: [], billing: fact.billingClass) }
            var columns = Array(repeating: [Int64](), count: splits.count)
            for (column, total) in growth.columns.enumerated() {
                let weights = column < 6 ? measured.map { $0.columns[column] } : splits.map(\.weight)
                let parts = apportion(total, weights: weights)
                for index in splits.indices { columns[index].append(parts[index]) }
            }
            return splits.indices.map { (splits[$0].utcHour, Figures(columns: columns[$0])) }
                .filter { !$0.1.isZero }
        }
    }
}

// MARK: - Storage

extension UsageLedgerStore {
    /// Creates the hourly tables if this ledger lacks them, and stamps when
    /// recording began. Idempotent; writable opens only.
    func ensureHourlyTables(nowMs: Int64) throws {
        // #150: every ledger round opens the store, and this ran a
        // `BEGIN IMMEDIATE` each time to create what already existed. Look
        // first; the write below is idempotent for the race of two openers.
        try requireWritable()
        if try hourlyTablesExist() { return }
        try inTransaction {
            for statement in UsageLedgerHourly.createStatements { try execute(statement) }
            try withStatement("INSERT OR IGNORE INTO ledger_metadata (key, value) VALUES (?, ?);") { statement in
                try self.bind(statement, 1, UsageLedgerHourly.startedAtKey)
                try self.bind(statement, 2, String(nowMs))
                try self.stepToCompletion(statement)
            }
        }
    }

    /// Read-only: both hourly tables exist and the start stamp is written, so
    /// `ensureHourlyTables` would change nothing.
    func hourlyTablesExist() throws -> Bool {
        let tables = try withStatement(
            "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('usage_hour_key', 'usage_hour');"
        ) { statement -> Int64 in
            _ = try self.stepRow(statement)
            return self.columnInt64(statement, 0) ?? 0
        }
        guard tables == Int64(UsageLedgerHourly.createStatements.count) else { return false }
        return try metadataValue(forKey: UsageLedgerHourly.startedAtKey) != nil
    }

    /// Adds one hour's growth. Inside the caller's transaction.
    func addHourInOpenTransaction(_ fact: UsageLedgerFact, utcHour: Int64, figures: UsageLedgerHourly.Figures) throws {
        try withStatement(
            "INSERT OR IGNORE INTO usage_hour_key (installation_id, measurement_source, harness, provider, model, "
                + "billing_class) VALUES (?, ?, ?, ?, ?, ?);"
        ) { statement in
            try self.bind(statement, 1, fact.installationID)
            try self.bind(statement, 2, fact.measurementSource)
            try self.bind(statement, 3, fact.harness.rawValue)
            try self.bind(statement, 4, fact.provider)
            try self.bind(statement, 5, fact.model)
            try self.bind(statement, 6, fact.billingClass.rawValue)
            try self.stepToCompletion(statement)
        }
        let columns = figures.columns
        try withStatement(
            "INSERT INTO usage_hour (hour, key_id, total_tokens, input_tokens, cache_read_tokens, cache_write_tokens, "
                + "output_tokens, api_calls, actual_micros, estimated_micros, subscription_micros, reported_micros, "
                + "api_price_micros, pay_per_use_micros, pay_per_use_estimated_micros) "
                + "SELECT ?, key_id, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? FROM usage_hour_key "
                + "WHERE installation_id = ? AND measurement_source = ? AND harness = ? AND provider = ? "
                + "AND model = ? AND billing_class = ? "
                + "ON CONFLICT (hour, key_id) DO UPDATE SET "
                + "total_tokens = total_tokens + excluded.total_tokens, "
                + "input_tokens = input_tokens + excluded.input_tokens, "
                + "cache_read_tokens = cache_read_tokens + excluded.cache_read_tokens, "
                + "cache_write_tokens = cache_write_tokens + excluded.cache_write_tokens, "
                + "output_tokens = output_tokens + excluded.output_tokens, "
                + "api_calls = api_calls + excluded.api_calls, "
                + "actual_micros = actual_micros + excluded.actual_micros, "
                + "estimated_micros = estimated_micros + excluded.estimated_micros, "
                + "subscription_micros = subscription_micros + excluded.subscription_micros, "
                + "reported_micros = reported_micros + excluded.reported_micros, "
                + "api_price_micros = api_price_micros + excluded.api_price_micros, "
                + "pay_per_use_micros = pay_per_use_micros + excluded.pay_per_use_micros, "
                + "pay_per_use_estimated_micros = pay_per_use_estimated_micros + excluded.pay_per_use_estimated_micros;"
        ) { statement in
            try self.bindInt64(statement, 1, utcHour)
            for (offset, value) in columns.enumerated() { try self.bindInt64(statement, Int32(2 + offset), value) }
            try self.bind(statement, 15, fact.installationID)
            try self.bind(statement, 16, fact.measurementSource)
            try self.bind(statement, 17, fact.harness.rawValue)
            try self.bind(statement, 18, fact.provider)
            try self.bind(statement, 19, fact.model)
            try self.bind(statement, 20, fact.billingClass.rawValue)
            try self.stepToCompletion(statement)
        }
    }

    /// One stored hour row, with its key and its machine.
    public struct HourRow: Equatable, Sendable {
        public let utcHour: Int64
        public let installationID: String
        public let machineID: String?
        public let measurementSource: String
        public let harness: String
        public let provider: String
        public let model: String
        public let billingClass: String
        public let figures: UsageLedgerHourly.Figures
    }

    /// The hour rows of `[fromUtcHour, toUtcHour]` for the allowed sources.
    /// Bounded: at most `limit` rows. A ledger whose hourly tables were never
    /// created (an older file opened read-only) has none.
    public func hourRows(fromUtcHour: Int64, toUtcHour: Int64, measurementSources: [String],
                         limit: Int = UsageLedgerQueryLimits.maximumLimit) throws -> (rows: [HourRow], truncated: Bool) {
        _ = try requireOpen()
        guard !measurementSources.isEmpty, measurementSources.count <= UsageLedgerQueryLimits.maximumMeasurementSources,
              toUtcHour >= fromUtcHour, toUtcHour - fromUtcHour <= 24 * UsageLedgerQueryLimits.maximumDayRange else {
            return ([], false)
        }
        for source in measurementSources {
            try UsageLedgerFact.validateIdentifier(source, field: "measurement_source", required: true)
        }
        let present = try queryText("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'usage_hour';")
        guard present != nil else { return ([], false) }
        let placeholders = Array(repeating: "?", count: measurementSources.count).joined(separator: ", ")
        let sql = "SELECT h.hour, k.installation_id, "
            + "(SELECT i.machine_id FROM installation i WHERE i.installation_id = k.installation_id), "
            + "k.measurement_source, k.harness, k.provider, k.model, k.billing_class, h.total_tokens, h.input_tokens, "
            + "h.cache_read_tokens, h.cache_write_tokens, h.output_tokens, h.api_calls, h.actual_micros, "
            + "h.estimated_micros, h.subscription_micros, h.reported_micros, h.api_price_micros, h.pay_per_use_micros, "
            + "h.pay_per_use_estimated_micros FROM usage_hour h JOIN usage_hour_key k ON k.key_id = h.key_id "
            + "WHERE h.hour BETWEEN ? AND ? AND k.measurement_source IN (\(placeholders)) "
            + "ORDER BY h.hour, h.key_id LIMIT ?;"
        var rows: [HourRow] = []
        try withStatement(sql) { statement in
            try self.bindAll(statement, [.int64(fromUtcHour), .int64(toUtcHour)]
                + measurementSources.map { .text($0) } + [.int64(Int64(limit + 1))])
            while try self.stepRow(statement) {
                guard let hour = self.columnInt64(statement, 0), let installation = self.columnText(statement, 1),
                      let source = self.columnText(statement, 3), let harness = self.columnText(statement, 4),
                      let provider = self.columnText(statement, 5), let model = self.columnText(statement, 6),
                      let billing = self.columnText(statement, 7) else { continue }
                let columns = (8..<21).map { self.columnInt64(statement, Int32($0)) ?? 0 }
                rows.append(HourRow(utcHour: hour, installationID: installation, machineID: self.columnText(statement, 2),
                                    measurementSource: source, harness: harness, provider: provider, model: model,
                                    billingClass: billing, figures: UsageLedgerHourly.Figures(columns: columns)))
            }
        }
        let truncated = rows.count > limit
        return (Array(rows.prefix(limit)), truncated)
    }
}
