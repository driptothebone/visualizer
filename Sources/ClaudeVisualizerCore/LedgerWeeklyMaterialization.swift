import Foundation
import SQLite3

/// Durable derived state. Dirty IDs, contributions and running sums live in
/// SQLite, so savepoints, rollback, deletion and crash recovery share the facts'
/// exact transaction boundary. No process memo can acknowledge uncommitted work.
extension UsageLedgerStore {
    static let weeklyStatements = [
        "CREATE TABLE IF NOT EXISTS weekly_state(key TEXT PRIMARY KEY,value TEXT NOT NULL)",
        "CREATE TABLE IF NOT EXISTS weekly_dirty(fact_id INTEGER PRIMARY KEY)",
        "CREATE TABLE IF NOT EXISTS weekly_contribution(fact_id INTEGER PRIMARY KEY, installation TEXT NOT NULL, harness TEXT NOT NULL, week TEXT NOT NULL, grain TEXT NOT NULL, profile TEXT NOT NULL, parent TEXT, child TEXT, tokens INTEGER NOT NULL, active INTEGER NOT NULL, cost INTEGER NOT NULL, unknown INTEGER NOT NULL)",
        "CREATE INDEX IF NOT EXISTS weekly_contribution_scope ON weekly_contribution(installation,harness,week,grain)",
        "CREATE TABLE IF NOT EXISTS weekly_running(installation TEXT NOT NULL,harness TEXT NOT NULL,week TEXT NOT NULL,grain TEXT NOT NULL,n INTEGER NOT NULL,tokens INTEGER NOT NULL,active INTEGER NOT NULL,cost INTEGER NOT NULL,unknown INTEGER NOT NULL,sessions INTEGER NOT NULL,PRIMARY KEY(installation,harness,week,grain))",
    ] + ["INSERT", "UPDATE", "DELETE"].map { operation -> String in
        let row = operation == "DELETE" ? "OLD" : "NEW"
        return "CREATE TRIGGER IF NOT EXISTS weekly_metadata_\(operation.lowercased()) AFTER \(operation) ON ledger_metadata WHEN \(row).key GLOB 'self_hosted_*' BEGIN INSERT INTO weekly_dirty SELECT f.fact_id FROM usage_fact f WHERE f.billing_class='localSelfHosted' ON CONFLICT(fact_id) DO NOTHING; END"
    } + ["INSERT", "UPDATE", "DELETE"].flatMap { operation -> [String] in
        let row = operation == "DELETE" ? "OLD" : "NEW"
        return ["usage_fact", "usage_money"].map { table in
            let previous = operation == "UPDATE" ? " INSERT INTO weekly_dirty VALUES(OLD.fact_id) ON CONFLICT(fact_id) DO NOTHING;" : ""
            return "CREATE TRIGGER IF NOT EXISTS weekly_\(table)_\(operation.lowercased()) AFTER \(operation) ON \(table) BEGIN INSERT INTO weekly_dirty VALUES(\(row).fact_id) ON CONFLICT(fact_id) DO NOTHING;\(previous) END"
        }
    }

    func ensureWeeklyMaterialization() throws {
        weeklyMaterializationReady = true
        let version = weeklyProjectionVersion()
        if try weeklyState("weekly_projection_version") != version {
            try inTransaction { try rebuildWeeklyMaterialization(version: version) }
        } else {
            try checkWeeklyConsistency()
        }
    }

    /// Price table plus the current self-hosted price preferences. A change in
    /// either one invalidates materialized money.
    func weeklyProjectionVersion() -> String {
        let data = weeklyPriceDefaults.data(forKey: SelfHostedModels.defaultsKey)
        if let memo = weeklyPriceDigestMemo, memo.data == data { return PricingProvenance.current.snapshotID + ":" + memo.digest }
        let digest = CLILedgerText.sha256Hex(data?.base64EncodedString() ?? "")
        weeklyPriceDigestMemo = (data, digest)
        return PricingProvenance.current.snapshotID + ":" + digest
    }

    /// On an open writer, a changed price preference reprices every self-hosted
    /// contribution (unchanged facts included) inside the caller's transaction.
    /// The version moves with the dirty marks, so a rollback undoes both.
    func syncWeeklyPricePreferences() throws {
        guard weeklyMaterializationReady, !isReadOnly else { return }
        let version = weeklyProjectionVersion()
        guard let stored = try weeklyState("weekly_projection_version"), stored != version else { return }
        try execute("INSERT OR IGNORE INTO weekly_dirty SELECT fact_id FROM usage_fact WHERE billing_class='localSelfHosted';")
        try setWeeklyState("weekly_projection_version", version)
    }

    /// True when the durable projection was priced under different preferences.
    /// A missing projection (older ledger, no tables) is not stale.
    func weeklyPricesAreStale() -> Bool {
        guard let stored = (try? weeklyState("weekly_projection_version")) ?? nil else { return false }
        return stored != weeklyProjectionVersion()
    }

    /// Slow safety net, not the working-agent update path. Corrections and its
    /// clock commit together; a failed check is retried, never marked settled.
    public func checkWeeklyConsistency(now: Date = Date(), force: Bool = false) throws {
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let checked = Int64(try weeklyState("weekly_projection_checked_ms") ?? "0") ?? 0
        guard force || ms - checked >= 6 * 3600 * 1000 else { return }
        try inTransaction {
            var scopes = try withStatement("SELECT DISTINCT installation,week FROM weekly_running") { s -> Set<[String]> in
                var result = Set<[String]>()
                while try stepRow(s) { result.insert([columnText(s,0)!,columnText(s,1)!]) }
                return result
            }
            try withStatement("SELECT DISTINCT installation_id,day_key,week_key FROM usage_fact") { s in
                while try stepRow(s) {
                    let week = columnText(s,1).flatMap { AccountingCalendar.date(fromDayKey:$0) }.map { AccountingCalendar.weekKey(for:$0) } ?? columnText(s,2)
                    if let week { scopes.insert([columnText(s,0)!,week]) }
                }
            }
            var mismatch = false
            for scope in scopes {
                let installation = scope[0], week = scope[1]
                if try readWeeklyMaterialization(weekKey: week, installationID: installation) != LedgerWeeklyTotals.readComplete(store: self, weekKey: week, installationID: installation) { mismatch = true }
            }
            if mismatch {
                NSLog("Weekly ledger consistency mismatch; correcting durable projection")
                try rebuildWeeklyMaterialization(version: try weeklyState("weekly_projection_version") ?? "")
            }
            try setWeeklyState("weekly_projection_checked_ms", String(ms))
        }
    }

    private func rebuildWeeklyMaterialization(version: String) throws {
        SettledWork.shared.add(.weeklyFullRecomputes)
        try execute("DELETE FROM weekly_contribution")
        try execute("DELETE FROM weekly_running")
        try execute("INSERT OR IGNORE INTO weekly_dirty SELECT fact_id FROM usage_fact;")
        try flushWeeklyMaterialization()
        try setWeeklyState("weekly_projection_version", version)
        try setWeeklyState("weekly_projection_checked_ms", String(Self.currentMilliseconds()))
    }

    private func weeklyState(_ key: String) throws -> String? {
        try withStatement("SELECT value FROM weekly_state WHERE key=?") { s in
            try bind(s,1,key); return try stepRow(s) ? columnText(s,0) : nil
        }
    }
    private func setWeeklyState(_ key: String, _ value: String) throws {
        try withStatement("INSERT OR REPLACE INTO weekly_state VALUES(?,?)") { s in
            try bind(s,1,key); try bind(s,2,value); try stepToCompletion(s)
        }
    }
    private struct Contribution: Equatable {
        var id: Int64
        var installation: String, harness: String, week: String, grain: String, profile: String
        var parent: String?, child: String?
        var tokens: Int64, active: Int64, cost: Int64, unknown: Int64
        var scope: [String] { [installation, harness, week, grain] }
        var topology: [String?] { scope.map { Optional($0) } + [profile, parent, child] }
        var bindings: [UsageLedgerBinding] {
            [.int64(id)] + [installation,harness,week,grain,profile].map { .text($0) }
                + [.text(parent), .text(child)] + [tokens,active,cost,unknown].map { .int64($0) }
        }
    }

    func flushWeeklyMaterialization() throws {
        guard weeklyMaterializationReady else { return }
        try syncWeeklyPricePreferences()
        let ids = try withStatement("SELECT fact_id FROM weekly_dirty") { statement -> [Int64] in
            var ids: [Int64] = []
            while try stepRow(statement) { if let id = columnInt64(statement, 0) { ids.append(id) } }
            return ids
        }
        guard !ids.isEmpty else { return }
        // #220. Preparing the price and coverage expressions costs more than
        // looking up a row. Keep one statement for the whole dirty set. Only
        // the fact ID changes, including when a deletion has no current row.
        let sources = LedgerWeeklyTotals.measurementSources
        let marks = Array(repeating: "?", count: sources.count).joined(separator: ",")
        let sql = """
            SELECT f.installation_id, f.harness, f.period_grain, f.day_key, f.week_key, coalesce(f.profile_id,''),
                   f.parent_session_id, f.child_session_id, coalesce(f.total_tokens,0), coalesce(f.active_milliseconds,0),
                   CASE WHEN f.harness='opencode' THEN coalesce(\(UsagePricingResolution.moneySQL(.sourceReportedUnknown)),0)
                        ELSE \(UsagePricingResolution.apiPriceSQL) END, \(LedgerWeeklyTotals.unknownPriceSQL)
            FROM usage_fact f WHERE f.fact_id=? AND f.measurement_source IN (\(marks))
            """
        let topologyDeltas = try withStatement(sql) { statement in
            for (index, source) in sources.enumerated() {
                try bind(statement, Int32(index + 2), source)
            }
            return try withRepeatedStatements {
                try updateWeeklyContributions(ids: ids, statement: statement)
            }
        }
        var topologyScopes = Set<[String]>()
        for (topology, delta) in topologyDeltas where delta != 0 {
            let scope = topology.prefix(4).map { $0! }
            guard !topologyScopes.contains(scope) else { continue }
            let count = try withStatement("SELECT count(*) FROM weekly_contribution WHERE installation=? AND harness=? AND week=? AND grain=? AND profile=? AND parent IS ? AND child IS ?") { s -> Int64 in
                try bindAll(s, topology.map { .text($0) }); _ = try stepRow(s); return columnInt64(s,0)!
            }
            if count == 0 || count - delta == 0 { topologyScopes.insert(scope) }
        }
        for scope in topologyScopes {
            // Only topology changes walk lineage. Revisions of one working
            // session's counters never revisit historical conversation graphs.
            let count = try withStatement("SELECT DISTINCT profile,parent,child FROM weekly_contribution WHERE installation=? AND harness=? AND week=? AND grain=? AND child IS NOT NULL ORDER BY profile,parent,child") { s -> Int in
                try bindAll(s, scope.map { .text($0) })
                var roots = Set<String>(), parents: [String:String] = [:]
                while try stepRow(s) {
                    let prefix = columnText(s,0)! + "|", child = columnText(s,2)!
                    roots.insert(prefix + child)
                    if let parent = columnText(s,1), parent != child { parents[prefix + child] = prefix + parent }
                }
                return Set(roots.map { child in
                    var root = child, seen = Set<String>()
                    while let parent = parents[root], seen.insert(root).inserted { root = parent }
                    return root
                }).count
            }
            try withStatement("UPDATE weekly_running SET sessions=? WHERE installation=? AND harness=? AND week=? AND grain=?") { s in
                try bindAll(s, [.int64(Int64(count))] + scope.map { .text($0) }); try stepToCompletion(s)
            }
        }
        try execute("DELETE FROM weekly_dirty")
    }

    private func weeklyContribution(
        id: Int64, statement s: OpaquePointer, weeks: inout [String: String]
    ) throws -> Contribution? {
        try bindInt64(s, 1, id)
        defer { sqlite3_reset(s) }
        guard try stepRow(s) else { return nil }
        let grain = columnText(s, 2)!
        let week: String
        if grain == "day", let day = columnText(s, 3) {
            if let known = weeks[day] {
                week = known
            } else {
                guard let date = AccountingCalendar.date(fromDayKey: day) else { return nil }
                week = AccountingCalendar.weekKey(for: date)
                weeks[day] = week
            }
        } else if let key = columnText(s, 4) {
            week = key
        } else {
            return nil
        }
        return Contribution(
            id: id, installation: columnText(s, 0)!, harness: columnText(s, 1)!, week: week,
            grain: grain, profile: columnText(s, 5)!, parent: columnText(s, 6), child: columnText(s, 7),
            tokens: columnInt64(s, 8)!, active: columnInt64(s, 9)!, cost: columnInt64(s, 10)!, unknown: columnInt64(s, 11)!
        )
    }

    private func updateWeeklyContributions(
        ids: [Int64], statement: OpaquePointer
    ) throws -> [[String?]: Int64] {
        var topologyDeltas: [[String?]: Int64] = [:]
        var weeks: [String: String] = [:]
        for id in ids {
            let old = try withStatement("SELECT * FROM weekly_contribution WHERE fact_id=?") { s -> Contribution? in
                try bindInt64(s, 1, id)
                guard try stepRow(s) else { return nil }
                return Contribution(
                    id: id, installation: columnText(s, 1)!, harness: columnText(s, 2)!, week: columnText(s, 3)!,
                    grain: columnText(s, 4)!, profile: columnText(s, 5)!, parent: columnText(s, 6), child: columnText(s, 7),
                    tokens: columnInt64(s, 8)!, active: columnInt64(s, 9)!, cost: columnInt64(s, 10)!, unknown: columnInt64(s, 11)!
                )
            }
            let fresh = try weeklyContribution(id: id, statement: statement, weeks: &weeks)
            guard old != fresh else { continue }
            SettledWork.shared.add(.weeklyDeltaFacts)
            for (value, sign) in [(old, Int64(-1)), (fresh, Int64(1))] {
                guard let value else { continue }
                try withStatement("""
                    INSERT INTO weekly_running VALUES(?,?,?,?,?,?,?,?,?,0)
                    ON CONFLICT(installation,harness,week,grain) DO UPDATE SET
                      n=n+excluded.n, tokens=tokens+excluded.tokens, active=active+excluded.active,
                      cost=cost+excluded.cost, unknown=unknown+excluded.unknown
                    """) { s in
                    let delta = [1, value.tokens, value.active, value.cost, value.unknown]
                    try bindAll(s, value.scope.map { .text($0) } + delta.map { .int64($0 * sign) })
                    try stepToCompletion(s)
                }
                topologyDeltas[value.topology, default: 0] += sign
            }
            if old != nil {
                try withStatement("DELETE FROM weekly_contribution WHERE fact_id=?") { s in
                    try bindInt64(s, 1, id)
                    try stepToCompletion(s)
                }
            }
            if let fresh {
                try withStatement("INSERT INTO weekly_contribution VALUES(?,?,?,?,?,?,?,?,?,?,?,?)") { s in
                    try bindAll(s, fresh.bindings)
                    try stepToCompletion(s)
                }
            }
        }
        return topologyDeltas
    }

    func readWeeklyMaterialization(weekKey: String, installationID: String?) throws -> [SessionProvider: LedgerWeeklyTotals.Value] {
        guard UsageLedgerWeekSpan(weekKey: weekKey) != nil else { throw UsageLedgerError.invalidArgument("invalid weekly headline period") }
        // Settings-only change: nothing dirtied a fact, so reprice before reading.
        // A read-only store cannot persist repricing and answers from the oracle.
        if weeklyPricesAreStale() {
            if isReadOnly { return try LedgerWeeklyTotals.readComplete(store: self, weekKey: weekKey, installationID: installationID) }
            try inTransaction { try flushWeeklyMaterialization() }
        }
        let ownsSnapshot = isAutocommitting
        if ownsSnapshot { try withStatement("BEGIN DEFERRED") { try stepToCompletion($0) } }
        defer { if ownsSnapshot { try? withStatement("ROLLBACK") { try stepToCompletion($0) } } }
        let local = try installationID ?? metadataValue(forKey: "local_installation_id")
        var values: [SessionProvider: LedgerWeeklyTotals.Value] = [:]
        for (provider,harness) in [(SessionProvider.claude,UsageHarness.claudeCode),(.codex,.codexCLI),(.hermes,.hermes),(.opencode,.opencode)] {
            values[provider] = try withStatement("SELECT tokens,active,cost,sessions,unknown FROM weekly_running WHERE installation=? AND harness=? AND week=? AND n>0 ORDER BY CASE grain WHEN 'day' THEN 0 ELSE 1 END LIMIT 1") { s in
                try bindAll(s,[.text(local),.text(harness.rawValue),.text(weekKey)])
                guard try stepRow(s) else { return .init(tokens: 0,activeSeconds: 0,costUSD: 0,sessionCount: 0) }
                return .init(tokens: Int(columnInt64(s,0)!),activeSeconds: Double(columnInt64(s,1)!)/1000,costUSD: Double(columnInt64(s,2)!)/1_000_000,sessionCount: Int(columnInt64(s,3)!),unpricedFacts: Int(columnInt64(s,4)!))
            }
        }
        return values
    }
}
