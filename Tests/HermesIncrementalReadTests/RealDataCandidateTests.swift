import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #177 phase A: the two query fixes proven on real data. Self-hosted
/// route/peer lookups run only for localSelfHosted facts, and the Hermes
/// new-message tail seeks the rowid range instead of scanning an index.
final class RealDataCandidateTests: XCTestCase {
    // MARK: - SQLite helpers

    private static func rows(_ db: OpaquePointer, _ sql: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)), file: file, line: line)
        let s = try XCTUnwrap(statement, file: file, line: line)
        defer { sqlite3_finalize(s) }
        var out: [String] = []
        while sqlite3_step(s) == SQLITE_ROW {
            out.append((0..<sqlite3_column_count(s)).map { column in
                sqlite3_column_text(s, column).map { String(cString: $0) } ?? "NULL"
            }.joined(separator: "|"))
        }
        return out
    }

    /// EXPLAIN QUERY PLAN detail lines (column 3).
    private static func plan(_ db: OpaquePointer, _ sql: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &statement, nil), SQLITE_OK,
                       String(cString: sqlite3_errmsg(db)), file: file, line: line)
        let s = try XCTUnwrap(statement, file: file, line: line)
        defer { sqlite3_finalize(s) }
        var details: [String] = []
        while sqlite3_step(s) == SQLITE_ROW { details.append(String(cString: sqlite3_column_text(s, 3))) }
        return details
    }

    /// The tail query exactly as it was before #177 (planner's choice).
    private static func oldTailSQL(after rowID: Int64) -> String {
        "SELECT session_id AS id, MAX(rowid) AS latest FROM messages WHERE rowid > \(rowID) GROUP BY session_id LIMIT 50001;"
    }

    // MARK: - Self-hosted lookup guard

    /// From the #177 prototype: the guarded expressions on a bare table.
    func testSelfHostedLookupGuardPreservesLocalAndUnknown() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        let d = try XCTUnwrap(db)
        defer { sqlite3_close(d) }
        XCTAssertEqual(sqlite3_exec(d, "CREATE TABLE ledger_metadata(key TEXT PRIMARY KEY,value TEXT); CREATE TABLE usage_fact(installation_id TEXT,profile_id TEXT,child_session_id TEXT,model TEXT,measurement_source TEXT,source_event_id TEXT,billing_class TEXT);", nil, nil, nil), SQLITE_OK)
        try UsagePricingResolution.register(on: d)
        let route = SelfHostedModels.routeKey(installation: "i", profile: "p", session: "s", model: "m")
        let peer = SelfHostedModels.peerKey(installation: "i", source: "src", event: "e")
        // Only valid local metadata is persisted by the production writers.
        XCTAssertEqual(sqlite3_exec(d, "INSERT INTO ledger_metadata VALUES ('\(route)','localhost'),('\(peer)','{}'); INSERT INTO usage_fact VALUES ('i','p','s','m','src','e','localSelfHosted'),('j','p','s','m','src','e','unknown'),('j','p','s','m','src','e','meteredAPI');", nil, nil, nil), SQLITE_OK)
        let values = try Self.rows(d, "SELECT \(UsagePricingResolution.hostSQL), \(UsagePricingResolution.peerSQL) FROM usage_fact f ORDER BY rowid")
        XCTAssertEqual(values, ["localhost|{}", "|{}", "|{}"])
    }

    private func ledgerFixture(defaults: UserDefaults, _ body: (UsageLedgerStore) throws -> Void) throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        guard let physical = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(physical) }
        let root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("vz177a-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path, selfHostedDefaults: defaults)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        try body(store)
    }

    /// 1,000 tokens (500 input + 500 output).
    private func fact(_ event: String, session: String, provider: String, model: String, billing: BillingClass) -> UsageLedgerFact {
        let day = "2026-11-10"
        return .init(installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                     sourceEventID: event, sourceRevision: 1, harness: UsageHarness(rawValue: "hermes")!,
                     profileID: "fixture", parentSessionID: nil, childSessionID: session,
                     provider: provider, model: model, billingClass: billing,
                     quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                     counts: .init(totalTokens: 1000, inputTokens: 500, outputTokens: 500, apiCallCount: 1, activeMilliseconds: 1),
                     money: [], sourceAtMs: Int64(AccountingCalendar.date(fromDayKey: day)!.addingTimeInterval(43200).timeIntervalSince1970 * 1000),
                     observedAtMs: 1)
    }

    /// Every pricing column the report/history/weekly queries read, per fact.
    private static let pricingColumns: [String] = [
        UsagePricingResolution.apiPriceSQL, UsagePricingResolution.modelSQL, UsagePricingResolution.gapSQL,
        UsagePricingResolution.contextTierEstimateSQL, UsagePricingResolution.userPriceSQL,
        UsagePricingResolution.noPriceTokensSQL, UsagePricingResolution.noPriceLocalSQL,
        UsagePricingResolution.equivalentSQL, UsagePricingResolution.moneySQL(.subscriptionAPIEquivalent),
        UsagePricingResolution.moneySQL(.estimatedAPI),
    ]
    /// The two lookups exactly as they were before #177 (unguarded).
    private static let oldHostSQL = "coalesce((SELECT value FROM ledger_metadata WHERE key = vis_self_hosted_key(f.installation_id, coalesce(f.profile_id,''), coalesce(f.child_session_id,''), f.model)), '')"
    private static let oldPeerSQL = "coalesce((SELECT value FROM ledger_metadata WHERE key = vis_self_hosted_peer_key(f.installation_id,f.measurement_source,f.source_event_id)), '{}')"
    private static func unguarded(_ sql: String) -> String {
        sql.replacingOccurrences(of: UsagePricingResolution.hostSQL, with: oldHostSQL)
            .replacingOccurrences(of: UsagePricingResolution.peerSQL, with: oldPeerSQL)
    }

    private func priced(_ store: UsageLedgerStore, guarded: Bool) throws -> [String: [String]] {
        let columns = Self.pricingColumns.map { guarded ? $0 : Self.unguarded($0) }
        if !guarded { XCTAssertFalse(columns.joined().contains("CASE WHEN f.billing_class = 'localSelfHosted' THEN coalesce((SELECT m.value"), "the control really is the old SQL") }
        return try store.withStatement("SELECT f.source_event_id, \(columns.joined(separator: ", ")) FROM usage_fact f ORDER BY f.source_event_id") { s in
            var out: [String: [String]] = [:]
            while try store.stepRow(s) {
                let event = store.columnText(s, 0) ?? ""
                out[event] = (1...columns.count).map { store.columnText(s, Int32($0)) ?? "NULL" }
            }
            return out
        }
    }

    func testLocalSelfHostedFactKeepsItsSelfHostedPriceAndOtherClassesAreUnchanged() throws {
        try IsolatedDefaults.with("vz177a-pricing") { defaults in
            try ledgerFixture(defaults: defaults) { store in
                try store.recordSelfHostedRoute(installation: "local", profile: "fixture", session: "local-session", model: "default", endpoint: "http://node.local:8000/v1")
                try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture local", prices: ["1", "1", "1", "1"]),
                                          host: "node.local", detectedModel: "default", defaults: defaults)
                _ = try store.apply(facts: [
                    fact("a-local", session: "local-session", provider: "self-hosted", model: "default", billing: .localSelfHosted),
                    fact("b-local-no-route", session: "other-session", provider: "self-hosted", model: "default", billing: .localSelfHosted),
                    fact("c-metered", session: "api-session", provider: "xai", model: "grok-4.3", billing: .meteredAPI),
                    fact("c-metered-rate-missing", session: "api-session", provider: "anthropic", model: "claude-sonnet-9-9", billing: .meteredAPI),
                    fact("d-subscription", session: "sub-session", provider: "xai", model: "grok-4.3", billing: .subscriptionIncluded),
                    fact("d-subscription-priced", session: "sub-session", provider: "anthropic", model: "claude-sonnet-4-5", billing: .subscriptionIncluded),
                    fact("d-subscription-rate-missing", session: "sub-session", provider: "anthropic", model: "claude-sonnet-9-9", billing: .subscriptionIncluded),
                    fact("e-unknown", session: "unknown-session", provider: "mystery", model: "mystery-model", billing: .unknown),
                    fact("f-unknown-local-model", session: "unknown-session", provider: "self-hosted", model: "default", billing: .unknown),
                ])
                let guarded = try priced(store, guarded: true)
                let unguarded = try priced(store, guarded: false)
                XCTAssertEqual(guarded.count, 9)
                // The local fact still resolves through its route: 1,000 tokens at 1 USD/M = 1,000 micro-USD.
                XCTAssertEqual(guarded["a-local"]?[0], "1000", "self-hosted API-equivalent price")
                XCTAssertEqual(guarded["a-local"]?[1], "Fixture local", "self-hosted display name")
                XCTAssertEqual(guarded["a-local"]?[4], "1", "your-price provenance")
                // Every billing class answers exactly as the unguarded SQL did.
                XCTAssertEqual(guarded, unguarded)
                // Non-local classes priced from the published tables, not from a route.
                XCTAssertNotEqual(guarded["c-metered"]?[0], "0", "\(guarded)")
                XCTAssertEqual(guarded["c-metered"]?[1], "grok-4.3")
                XCTAssertNotEqual(guarded["d-subscription"]?[0], "0", "\(guarded)")
                XCTAssertEqual(guarded["c-metered-rate-missing"]?[2], "rateMissing")
                XCTAssertEqual(guarded["d-subscription-priced"]?[2], "NULL")
                XCTAssertEqual(guarded["d-subscription-rate-missing"]?[2], "rateMissing")
                XCTAssertNotEqual(guarded["d-subscription-priced"]?[0], "0")
                XCTAssertEqual(guarded["e-unknown"]?[0], "0", "unknown stays unpriced")
                XCTAssertEqual(guarded["e-unknown"]?[2], "routeMissing")
                XCTAssertEqual(guarded["b-local-no-route"]?[2], "rateMissing", "a local fact without route evidence stays unpriced")
            }
        }
    }

    /// The one case the guard answers differently: a non-local fact whose
    /// (installation, profile, session, model) route key collides with a
    /// recorded self-hosted route (same session and model name used through
    /// a public API too). The unguarded SQL gave it the self-hosted rate; it
    /// now keeps its own billing class's price.
    func testNonLocalFactSharingALocalRouteKeyIsNoLongerPricedAsSelfHosted() throws {
        try IsolatedDefaults.with("vz177a-collision") { defaults in
            try ledgerFixture(defaults: defaults) { store in
                try store.recordSelfHostedRoute(installation: "local", profile: "fixture", session: "mixed", model: "default", endpoint: "http://node.local:8000/v1")
                try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture local", prices: ["1", "1", "1", "1"]),
                                          host: "node.local", detectedModel: "default", defaults: defaults)
                _ = try store.apply(facts: [
                    fact("a-local", session: "mixed", provider: "self-hosted", model: "default", billing: .localSelfHosted),
                    fact("b-metered", session: "mixed", provider: "openrouter", model: "default", billing: .meteredAPI),
                ])
                let guarded = try priced(store, guarded: true)
                let unguarded = try priced(store, guarded: false)
                XCTAssertEqual(guarded["a-local"], unguarded["a-local"])
                XCTAssertEqual(guarded["a-local"]?[0], "1000")
                XCTAssertEqual(unguarded["b-metered"]?[0], "1000", "control: the unguarded SQL borrowed the local route's price")
                XCTAssertEqual(guarded["b-metered"]?[0], "0", "a metered fact with an unlisted model stays unpriced, not self-hosted")
                XCTAssertEqual(guarded["b-metered"]?[1], "default")
            }
        }
    }

    // MARK: - Hermes new-message tail

    /// From the #177 prototype, on the production SQL: same groups as the
    /// planner's old choice, through the INTEGER PRIMARY KEY.
    func testRowIDTailSeekKeepsGroupsAndUsesPrimaryKey() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        let d = try XCTUnwrap(db)
        defer { sqlite3_close(d) }
        XCTAssertEqual(sqlite3_exec(d, "CREATE TABLE messages(id INTEGER PRIMARY KEY,session_id TEXT); CREATE INDEX idx_messages_session_id ON messages(session_id,id); INSERT INTO messages VALUES (1,'a'),(2,'b'),(3,'a'),(4,'b');", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try Self.rows(d, Self.oldTailSQL(after: 1)), try Self.rows(d, HermesSessionReadCursor.newMessagesSQL(after: 1)))
        XCTAssertEqual(try Self.rows(d, HermesSessionReadCursor.newMessagesSQL(after: 1)), ["a|3", "b|4"])
        XCTAssertTrue(try Self.plan(d, HermesSessionReadCursor.newMessagesSQL(after: 1)).joined().contains("INTEGER PRIMARY KEY (rowid>?)"))
    }

    /// On the stock Hermes schema (indexes copied verbatim), with and without
    /// ANALYZE statistics: the old query scans the session-id covering index;
    /// the production query seeks the rowid range and never scans messages.
    func testTailQueryPlanSeeksTheRowIDRangeAndDoesNotScanTheMessagesIndex() throws {
        let f = try HermesChangeKeyRound5Tests.StockFixture(sessions: 40, messagesPerSession: 12)
        defer { withExtendedLifetime(f) {} } // deinit closes f.db
        let db = try XCTUnwrap(f.db)
        for analyzed in [false, true] {
            if analyzed { try f.sql("ANALYZE;") }
            let old = try Self.plan(db, Self.oldTailSQL(after: 400))
            // Real Hermes DBs pick idx_messages_session_id; this small fixture
            // picks another session-leading covering index. Either is a scan.
            XCTAssertTrue(old.contains { $0.hasPrefix("SCAN messages USING COVERING INDEX idx_messages_session") },
                          "control: the planner's old choice scans a session index, analyzed \(analyzed): \(old)")
            let new = try Self.plan(db, HermesSessionReadCursor.newMessagesSQL(after: 400))
            XCTAssertTrue(new.contains { $0.hasPrefix("SEARCH messages USING INTEGER PRIMARY KEY (rowid>?)") }, "analyzed \(analyzed): \(new)")
            XCTAssertFalse(new.contains { $0.hasPrefix("SCAN messages") }, "analyzed \(analyzed): \(new)")
            XCTAssertFalse(new.contains { $0.contains("idx_messages") }, "analyzed \(analyzed): \(new)")
        }
    }

    /// The same sessions and newest rowids for every watermark, including a
    /// deleted tail and rows appended out of session order.
    func testTailQueryResultsEqualThePlannersOldChoiceForEveryWatermark() throws {
        let f = try HermesChangeKeyRound5Tests.StockFixture(sessions: 12, messagesPerSession: 5)
        defer { withExtendedLifetime(f) {} } // deinit closes f.db
        let db = try XCTUnwrap(f.db)
        let at = f.now.timeIntervalSince1970
        for round in 0..<30 {
            try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s\((round * 7) % 12)','assistant','late \(round)',\(at + Double(round)));")
        }
        try f.sql("DELETE FROM messages WHERE id IN (SELECT id FROM messages ORDER BY id DESC LIMIT 3); DELETE FROM messages WHERE session_id='s5';")
        let head = try XCTUnwrap(f.scalar("SELECT MAX(rowid) FROM messages;"))
        for watermark in Int64(-1)...(head + 1) {
            let old = try Self.rows(db, Self.oldTailSQL(after: watermark))
            let new = try Self.rows(db, HermesSessionReadCursor.newMessagesSQL(after: watermark))
            XCTAssertEqual(new, old, "watermark \(watermark)")
        }
        XCTAssertEqual(try Self.rows(db, HermesSessionReadCursor.newMessagesSQL(after: head)), [])
    }

    /// The cursor itself sends exactly this SQL, and an appended message is
    /// still seen as a change on the incremental (non-reconcile) round.
    func testCursorSendsTheRowIDSeekAndStillSeesAppendedMessages() throws {
        let f = try HermesChangeKeyRound5Tests.StockFixture(sessions: 20)
        defer { withExtendedLifetime(f) {} } // deinit closes f.db
        let cursor = HermesSessionReadCursor()
        var tails: [String] = []
        func prepare(_ offset: Double) throws -> HermesSessionReadCursor.Batch {
            let batch = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(offset), query: { url, sql in
                if sql.contains("MAX(rowid) AS latest FROM messages") && sql.contains("GROUP BY session_id") { tails.append(sql) }
                return ReadOnlySQLiteQuery.query(databaseURL: url, sql: sql)
            }))
            cursor.commit(batch)
            return batch
        }
        let head = try XCTUnwrap(f.scalar("SELECT MAX(rowid) FROM messages;"))
        _ = try prepare(0)
        XCTAssertEqual(tails, [HermesSessionReadCursor.newMessagesSQL(after: head)], "the first full pass asks past the head")
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s7','assistant','turn',\(f.now.timeIntervalSince1970 + 1));")
        let batch = try prepare(1)
        XCTAssertFalse(batch.fullReconcile)
        XCTAssertEqual(batch.changedIDs, ["s7"])
        XCTAssertEqual(tails.last, HermesSessionReadCursor.newMessagesSQL(after: head), "the incremental round asks past the committed watermark")
        let db = try XCTUnwrap(f.db)
        let steps = try Self.plan(db, try XCTUnwrap(tails.last))
        XCTAssertFalse(steps.contains { $0.hasPrefix("SCAN messages") }, "\(steps)")
    }
}
