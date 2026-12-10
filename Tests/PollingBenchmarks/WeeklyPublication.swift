import Foundation
import ClaudeVisualizerCore
import SQLite3

private var pricingEvaluations = 0
private var pricingEvaluationSeconds = 0.0
/// Count/time the scanner connection's actual SQL pricing callbacks, keeping
/// their stock semantics. Reflection is diagnostic-only; no production seam.
private func installPricingProbe(_ store: UsageLedgerStore) {
    guard let db = Mirror(reflecting: store).children.first(where: { $0.label == "handle" })?.value as? OpaquePointer else { fatalError("benchmark cannot inspect connection") }
    for name in ["vis_pricing_amount", "vis_pricing_equivalent"] {
        let equivalent = name == "vis_pricing_equivalent"
        let box = Unmanaged.passRetained(NSNumber(value: equivalent)).toOpaque()
        sqlite3_create_function_v2(db, name, 10, SQLITE_UTF8, box, { context, _, args in
            guard let args else { return }
            let start = Date(); pricingEvaluations += 1
            defer { pricingEvaluationSeconds += Date().timeIntervalSince(start) }
            func text(_ i: Int) -> String { sqlite3_value_text(args[i]).map { String(cString: $0) } ?? "" }
            func number(_ i: Int) -> Int64? { sqlite3_value_type(args[i]) == SQLITE_NULL ? nil : sqlite3_value_int64(args[i]) }
            let counts = UsageLedgerCounts(totalTokens: number(3), inputTokens: number(4), cacheReadTokens: number(6), cacheWriteTokens: number(7), outputTokens: number(5), apiCallCount: number(8))
            let billing = BillingClass(rawValue: text(1)) ?? .unknown
            let equivalent = Unmanaged<NSNumber>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue().boolValue
            let date: UsagePricingDate = sqlite3_value_type(args[9]) == SQLITE_NULL ? .unknown : .periodKey(text(9))
            let amount = equivalent ? UsagePricingResolution.apiEquivalent(provider: text(0), billing: billing, model: text(2), counts: counts, on: date)?.amount : UsagePricingResolution.estimate(provider: text(0), billing: billing, model: text(2), counts: counts, on: date)
            if let amount { sqlite3_result_int64(context, amount.amount.value) } else { sqlite3_result_null(context) }
        }, nil, nil, { if let pointer = $0 { Unmanaged<NSNumber>.fromOpaque(pointer).release() } })
    }
}

func runCursorRoutingBenchmark(folder: String) throws {
    let root = URL(fileURLWithPath: folder)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for history in [100, 1000] {
        let url = root.appendingPathComponent("cursor-\(history).db")
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let db = handle else { fatalError("fixture open") }
        defer { sqlite3_close(db) }
        func sql(_ text: String) {
            guard sqlite3_exec(db,text,nil,nil,nil) == SQLITE_OK else { fatalError(String(cString: sqlite3_errmsg(db))) }
        }
        sql("CREATE TABLE sessions(id TEXT PRIMARY KEY,started_at REAL,last_activity_at REAL,ended_at REAL,parent_session_id TEXT,archived INTEGER DEFAULT 0,title TEXT); CREATE INDEX activity ON sessions(COALESCE(last_activity_at,ended_at,started_at) DESC); CREATE TABLE messages(id INTEGER PRIMARY KEY,session_id TEXT,role TEXT,content TEXT,timestamp REAL); CREATE INDEX message_session ON messages(session_id,timestamp); CREATE TABLE session_model_usage(session_id TEXT,model TEXT); CREATE INDEX model_session ON session_model_usage(session_id); CREATE TABLE gateway_routing(entry_json TEXT);")
        let now = Date(timeIntervalSince1970: 1794312000)
        sql("BEGIN")
        for id in 0..<history {
            let at = now.timeIntervalSince1970-Double(600+id)
            sql("INSERT INTO sessions VALUES('s\(id)',\(at-100),\(at),\(at+1),NULL,0,'fixture'); INSERT INTO gateway_routing VALUES('{\"session_id\":\"s\(id)\",\"provider\":\"fixture\"}'); INSERT INTO session_model_usage VALUES('s\(id)','fixture');")
        }
        sql("COMMIT")
        let cursor = HermesSessionReadCursor()
        guard let initial = cursor.prepare(databaseURL: url,now: now) else { fatalError("initial cursor query failed") }
        cursor.commit(initial)
        var candidateRows = 0
        let start = Date()
        for round in 1...10 {
            sql("UPDATE sessions SET title='round-\(round)' WHERE id='s0'")
            guard let batch = cursor.prepare(databaseURL: url,now: now.addingTimeInterval(Double(round)),query: { url,sql in
                let result = ReadOnlySQLiteQuery.query(databaseURL: url,sql: sql)
                if sql.contains("AS signature"), let result,
                   let rows = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String:Any]] { candidateRows += rows.count }
                return result
            }) else { fatalError("working cursor query failed") }
            guard batch.changedIDs == ["s0"] else { fatalError("unexpected changed rows") }
            cursor.commit(batch)
        }
        print("CURSOR " + String(decoding: try JSONSerialization.data(withJSONObject: ["historicalSessions":history,"rounds":10,"candidateRows":candidateRows,"seconds":Date().timeIntervalSince(start)],options:[.sortedKeys]),as:UTF8.self))
    }
}

/// Matched synthetic active-agent replay; no installed or provider data.
func runWeeklyPublicationBenchmark(folder: String) throws {
    let root = URL(fileURLWithPath: folder)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = try UsageLedgerStore(path: root.appendingPathComponent("ledger.db").path)
    defer { store.close() }
    _ = try store.adoptLocalInstallation(proposedInstallationID: "bench", machineID: "bench", createdAtMs: 1)
    let now = ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z")!
    func fact(_ slot: Int, _ revision: Int) -> UsageLedgerFact {
        .init(installationID: "bench", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
              sourceEventID: "event-\(slot)", sourceRevision: Int64(revision), harness: .hermes,
              profileID: "bench", childSessionID: "session-\(slot)", provider: "anthropic", model: "claude-sonnet-4-5",
              billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-11-10",
              counts: .init(totalTokens: Int64(1000 + revision), inputTokens: 800, outputTokens: Int64(200 + revision)),
              money: [], sourceAtMs: Int64(now.timeIntervalSince1970 * 1000), observedAtMs: 1)
    }
    _ = try store.apply(facts: (0..<1000).map { fact($0, 0) }, cursors: [])
    let cache = LedgerWeeklyTotalsCache()
    let publication = UsageHistoryPublication(ledgerURL: root.appendingPathComponent("ledger.db"), fileURL: root.appendingPathComponent("history.json"))
    _ = try cache.read(store: store, weekKey: "2026-W46")
    _ = publication.refresh(now: now)
    installPricingProbe(store)
    pricingEvaluations = 0; pricingEvaluationSeconds = 0
    let counters = SettledWork.shared.snapshot()
    let start = Date(), initial = cache.aggregateReads, writes = publication.writeCount
    var weeklySeconds = 0.0, historySeconds = 0.0, ledgerSeconds = 0.0
    for round in 1...30 {
        var t = Date()
        _ = try store.apply(facts: [fact(0, round)], cursors: [])
        ledgerSeconds += Date().timeIntervalSince(t)
        t = Date(); _ = try cache.read(store: store, weekKey: "2026-W46")
        weeklySeconds += Date().timeIntervalSince(t)
        t = Date(); _ = publication.refresh(now: now.addingTimeInterval(Double(round * 5)))
        historySeconds += Date().timeIntervalSince(t)
    }
    let result: [String: Any] = ["rounds": 30, "roundSeconds": 5, "facts": 1000,
        "weeklyAggregates": cache.aggregateReads - initial, "historyPublications": publication.writeCount - writes,
        "scannerAndDeltaPricingEvaluations": pricingEvaluations, "scannerAndDeltaPricingSeconds": pricingEvaluationSeconds,
        "workCounters": Dictionary(uniqueKeysWithValues: SettledWork.shared.since(counters).map { ($0.key.rawValue,$0.value) }),
        "ledgerSeconds": ledgerSeconds, "weeklySeconds": weeklySeconds, "historySeconds": historySeconds,
        "wallSeconds": Date().timeIntervalSince(start),
        "tokens": try cache.read(store: store, weekKey: "2026-W46")[.hermes]!.tokens]
    print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
}
