import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore

final class HermesIncrementalReadTests: XCTestCase {
    private final class Fixture {
        let root: URL
        let url: URL
        var db: OpaquePointer?
        let now = Date(timeIntervalSince1970: 1_794_700_000)
        init(sessions: Int = 40) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("hermes150r3-\(UUID())")
            url = root.appendingPathComponent("state.db")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw NSError(domain: "fixture", code: 1) }
            try sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE sessions(id TEXT PRIMARY KEY, source TEXT DEFAULT 'cli', title TEXT,
              started_at REAL, last_activity_at REAL, ended_at REAL, end_reason TEXT,
              parent_session_id TEXT, archived INTEGER DEFAULT 0, model TEXT,
              input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0,
              cache_read_tokens INTEGER DEFAULT 0, cache_write_tokens INTEGER DEFAULT 0,
              api_call_count INTEGER DEFAULT 0, transcript_revision INTEGER DEFAULT 0,
              billing_provider TEXT, billing_mode TEXT, tool_call_count INTEGER DEFAULT 0, estimated_cost_usd REAL);
            CREATE INDEX activity ON sessions(COALESCE(last_activity_at,started_at) DESC,started_at DESC);
            CREATE TABLE messages(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT,
              content TEXT, timestamp REAL, display_kind TEXT);
            CREATE INDEX message_session ON messages(session_id,timestamp);
            CREATE TABLE session_model_usage(session_id TEXT,model TEXT,billing_provider TEXT DEFAULT '',
              billing_base_url TEXT DEFAULT '',billing_mode TEXT DEFAULT '',api_call_count INTEGER DEFAULT 0,
              input_tokens INTEGER DEFAULT 0,output_tokens INTEGER DEFAULT 0,cache_read_tokens INTEGER DEFAULT 0,
              cache_write_tokens INTEGER DEFAULT 0,estimated_cost_usd REAL DEFAULT 0,actual_cost_usd REAL DEFAULT 0,
              first_seen REAL,last_seen REAL,task TEXT DEFAULT '', reasoning_tokens INTEGER DEFAULT 0,
              cost_status TEXT,cost_source TEXT);
            CREATE INDEX model_session ON session_model_usage(session_id);
            """)
            for id in 0..<sessions {
                let activity = now.timeIntervalSince1970 - (id == 0 ? 1 : 3600)
                try sql("INSERT INTO sessions(id,title,started_at,last_activity_at,ended_at,model,input_tokens) VALUES('s\(id)','title\(id)',\(activity-100),\(activity),\(id == 0 ? "NULL" : String(activity+10)),'fixture',100); INSERT INTO session_model_usage(session_id,model,input_tokens,first_seen,last_seen) VALUES('s\(id)','fixture',100,\(activity-100),\(activity));")
            }
        }
        func sql(_ text: String) throws {
            guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "fixture", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
            }
        }
        deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: root) }
    }

    func testOneChangedSessionOnlyAcrossThirtyWorkingRounds() throws {
        let f = try Fixture()
        let cursor = HermesSessionReadCursor()
        cursor.commit(try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now)))
        for round in 1...30 {
            let at = f.now.timeIntervalSince1970 + Double(round)
            try f.sql("UPDATE sessions SET input_tokens=input_tokens+7,last_activity_at=\(at) WHERE id='s0'; INSERT INTO messages(session_id,role,content,timestamp) VALUES('s0','user','turn',\(at));")
            let batch = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(Double(round))))
            XCTAssertFalse(batch.fullReconcile)
            XCTAssertEqual(batch.changedIDs, ["s0"], "history is not hydrated or parsed again")
            cursor.commit(batch)
        }
    }

    func testHistoricalTimestampNewMessageAndEqualClockCounterChangeAreNotLost() throws {
        let f = try Fixture()
        let cursor = HermesSessionReadCursor()
        cursor.commit(try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now)))
        try f.sql("UPDATE sessions SET input_tokens=900 WHERE id='s0'; INSERT INTO messages(session_id,role,content,timestamp) VALUES('s12','user','old timestamp',1);")
        let changed = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(1)))
        XCTAssertEqual(changed.changedIDs, ["s0", "s12"])
    }

    func testHistoricalDeletionRenameAndNoFurtherWriteReconcile() throws {
        let f = try Fixture(sessions: 140)
        try f.sql("UPDATE sessions SET last_activity_at=1,ended_at=2 WHERE id IN ('s110','s111');")
        let cursor = HermesSessionReadCursor()
        cursor.commit(try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now)))
        try f.sql("DELETE FROM sessions WHERE id='s110'; UPDATE sessions SET title='renamed' WHERE id='s111';")
        cursor.commit(try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(1))))
        XCTAssertTrue(cursor.needsReconcile(at: f.now.addingTimeInterval(61)))
        let reconciled = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(61)))
        XCTAssertTrue(reconciled.fullReconcile)
        XCTAssertEqual(reconciled.changedIDs, ["s110", "s111"])
        cursor.commit(reconciled)
        XCTAssertFalse(cursor.needsReconcile(at: f.now.addingTimeInterval(120)))
    }

    func testTransientQueryFailureAndUncommittedBatchRetrySameCursor() throws {
        let f = try Fixture()
        let cursor = HermesSessionReadCursor()
        cursor.commit(try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now)))
        try f.sql("UPDATE sessions SET input_tokens=101 WHERE id='s0';")
        XCTAssertNil(cursor.prepare(databaseURL: f.url, now: f.now, query: { _, _ in nil }))
        let retry = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now))
        XCTAssertEqual(retry.changedIDs, ["s0"])
        let retryAfterPayloadFailure = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now))
        XCTAssertEqual(retryAfterPayloadFailure.changedIDs, ["s0"], "payload failure/rollback cannot acknowledge the cursor")
        cursor.commit(retryAfterPayloadFailure)
        XCTAssertEqual(cursor.prepare(databaseURL: f.url, now: f.now)?.changedIDs, [])
    }

    func testReadOnlyQuerySeesCommittedWALWithoutBlockingWriterOrAcceptingWrites() throws {
        let f = try Fixture()
        let stamp = SourceFileStamp.databaseGeneration(f.url)
        XCTAssertEqual(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: "SELECT id FROM sessions WHERE 0;"), "[]")
        XCTAssertNil(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: "UPDATE sessions SET input_tokens=999;"))
        XCTAssertNil(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: "SELECT no_such_column FROM sessions;"))
        XCTAssertEqual(SourceFileStamp.databaseGeneration(f.url), stamp, "reader never checkpoints or mutates the source")
        try f.sql("BEGIN IMMEDIATE; UPDATE sessions SET input_tokens=777 WHERE id='s0';")
        XCTAssertEqual(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: "SELECT input_tokens FROM sessions WHERE id='s0';"), "[{\"input_tokens\":100}]")
        try f.sql("COMMIT;")
        XCTAssertEqual(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: "SELECT input_tokens FROM sessions WHERE id='s0';"), "[{\"input_tokens\":777}]")
    }

    func testIncrementalLedgerSweepsHydrateOnlyChangedRowsAndAcknowledgeAfterCommit() throws {
        let f = try Fixture()
        let reader = HermesIncrementalLedgerReader()
        let ms = Int64(f.now.timeIntervalSince1970*1000)
        let first = reader.read(databasePath: f.url.path, profileID: "fixture", observedAtMs: ms, scope: "test")
        XCTAssertEqual(first.sweep.sessions.count, 40)
        XCTAssertEqual(first.sweep.modelRows.count, 40)
        reader.commit(first)
        for round in 1...20 {
            try f.sql("UPDATE sessions SET input_tokens=input_tokens+5 WHERE id='s0'; UPDATE session_model_usage SET input_tokens=input_tokens+5 WHERE session_id='s0';")
            let read = reader.read(databasePath: f.url.path, profileID: "fixture", observedAtMs: ms+Int64(round)*1000, scope: "test")
            XCTAssertTrue(read.sweep.isIncremental)
            XCTAssertEqual(read.sweep.sessions.map(\.sessionID), ["s0"])
            XCTAssertEqual(read.sweep.modelRows.map(\.sessionID), ["s0"])
            reader.commit(read)
        }
        let unchanged = reader.read(databasePath: f.url.path, profileID: "fixture", observedAtMs: ms+21_000, scope: "test")
        XCTAssertTrue(unchanged.sweep.sessions.isEmpty)
        XCTAssertTrue(unchanged.sweep.modelRows.isEmpty)
    }

    func testVisibleMessageDeletionAndInPlaceEditInvalidateWithoutMetadataClock() throws {
        let f = try Fixture(sessions: 2)
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES ('s0','user','real prompt',\(f.now.timeIntervalSince1970-2)),('s0','assistant','tail',\(f.now.timeIntervalSince1970-1));")
        let cursor = HermesSessionReadCursor()
        cursor.commit(try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now)))
        try f.sql("UPDATE messages SET content='[System note: synthetic]' WHERE id=1;")
        let edited = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(1)))
        XCTAssertEqual(edited.changedIDs, ["s0"], "visible turn classification must refresh on the next scan")
        cursor.commit(edited)
        try f.sql("DELETE FROM messages WHERE id=1;")
        let deleted = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(2)))
        XCTAssertEqual(deleted.changedIDs, ["s0"], "non-max message deletion changes visible detail even with unchanged clocks")
    }

    func testQuietHistoricalLedgerModelChangeIsReadOnNextRound() throws {
        let f = try Fixture(sessions: 140)
        try f.sql("UPDATE sessions SET last_activity_at=1,ended_at=2 WHERE id='s120';")
        let reader = HermesIncrementalLedgerReader()
        let ms = Int64(f.now.timeIntervalSince1970*1000)
        reader.commit(reader.read(databasePath: f.url.path, profileID: "fixture", observedAtMs: ms, scope: "quiet"))
        try f.sql("UPDATE session_model_usage SET input_tokens=777 WHERE session_id='s120';")
        let changed = reader.read(databasePath: f.url.path, profileID: "fixture", observedAtMs: ms+1000, scope: "quiet")
        XCTAssertEqual(changed.sweep.sessions.map(\.sessionID), ["s120"])
        XCTAssertEqual(changed.sweep.modelRows.first?.inputTokens, 777)
        XCTAssertTrue(changed.sweep.isIncremental)
    }

    func testWeeklyTurnCountsEqualFullRecomputationAcrossRandomChanges() throws {
        let f = try Fixture(sessions: 12)
        let reader = HermesIncrementalWeekTurns()
        let start = WeeklyCalendar.mondayWeekStart(containing: f.now)
        let end = WeeklyCalendar.mondayWeekStart(containing: start.addingTimeInterval(8*86400))
        var seed: UInt64 = 150
        for round in 0..<100 {
            seed = seed &* 6364136223846793005 &+ 1
            let id = Int(seed % 12), at = f.now.timeIntervalSince1970 + Double(round)
            let content = seed % 4 == 0 ? "[System note: fixture]" : "real prompt"
            try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s\(id)','user','\(content)',\(at));")
            if round % 7 == 0 { // Compaction copies must not double count turns.
                try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s\(id)','user','\(content)',\(at));")
            }
            let actual = try XCTUnwrap(reader.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(Double(round))))
            let fullJSON = try XCTUnwrap(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: HermesSessionRules.weekTurnCandidatesQuery(weekStart: start, weekEnd: end)))
            XCTAssertEqual(actual, HermesSessionRules.weekTurnCount(fromSQLiteJSON: Data(fullJSON.utf8)), "random round \(round)")
        }
        try f.sql("DELETE FROM messages WHERE session_id='s3'; UPDATE sessions SET source='subagent' WHERE id='s5';")
        let afterDeletion = try XCTUnwrap(reader.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(180)))
        let full = try XCTUnwrap(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: HermesSessionRules.weekTurnCandidatesQuery(weekStart: start, weekEnd: end)))
        XCTAssertEqual(afterDeletion, HermesSessionRules.weekTurnCount(fromSQLiteJSON: Data(full.utf8)))
        let reads = reader.sessionReads
        for _ in 0..<30 { _ = reader.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(181)) }
        XCTAssertEqual(reader.sessionReads, reads, "unchanged rounds read no session's turns")
    }

    func testWeeklyCacheDoesNotAliasExplicitLocalAndDefaultInstallation() throws {
        let f = try Fixture(sessions: 1)
        let store = try UsageLedgerStore(path: f.root.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "fixture-installation", machineID: "machine", createdAtMs: 1)
        let fact = weeklyFact(installation: "fixture-installation")
        _ = try store.apply(facts: [fact], cursors: [])
        let cache = LedgerWeeklyTotalsCache()
        _ = try cache.read(store: store, weekKey: "2026-W46")
        XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W46", installationID: "local"),
                       try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W46", installationID: "local"))
    }

    func testWeeklyCacheNeverSettlesTransactionLocalTotals() throws {
        let f = try Fixture(sessions: 1)
        let store = try UsageLedgerStore(path: f.root.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        let cache = LedgerWeeklyTotalsCache()
        let original = try cache.read(store: store, weekKey: "2026-W46")
        enum Rollback: Error { case fixture }
        XCTAssertThrowsError(try store.batched {
            _ = try store.apply(facts: [weeklyFact(installation: "local")], cursors: [])
            XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W46"),
                           try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W46"))
            throw Rollback.fixture
        })
        XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W46"), original)
    }

    private func weeklyFact(installation: String) -> UsageLedgerFact {
        UsageLedgerFact(installationID: installation, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
            sourceEventID: "fixture", sourceRevision: 1, harness: .hermes, profileID: "fixture",
            childSessionID: "session", provider: "fixture", model: "fixture", billingClass: .meteredAPI,
            quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-11-10",
            counts: .init(totalTokens: 777), money: [],
            sourceAtMs: Int64(ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z")!.timeIntervalSince1970*1000), observedAtMs: 1)
    }

    func testWeeklyLedgerGenerationCacheMatchesFullRecomputationAfterRandomRevisions() throws {
        let f = try Fixture(sessions: 1)
        let store = try UsageLedgerStore(path: f.root.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        let cache = LedgerWeeklyTotalsCache()
        let instant = Int64(ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z")!.timeIntervalSince1970 * 1000)
        var seed: UInt64 = 159
        for round in 0..<80 {
            seed = seed &* 2862933555777941757 &+ 3037000493
            let slot = seed % 8
            let fact = UsageLedgerFact(installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                sourceEventID: "event-\(slot)", sourceRevision: Int64(round), harness: .hermes, profileID: "fixture",
                parentSessionID: slot % 2 == 0 ? "root" : nil, childSessionID: "session-\(slot)", provider: "fixture", model: "fixture",
                billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-11-10",
                counts: .init(totalTokens: Int64(seed%10000), activeMilliseconds: Int64(seed%1000)), money: [],
                sourceAtMs: instant, observedAtMs: instant+Int64(round))
            _ = try store.apply(facts: [fact], cursors: [])
            XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W46"), try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W46"))
        }
        let reads = cache.aggregateReads
        for _ in 0..<30 { _ = try cache.read(store: store, weekKey: "2026-W46") }
        XCTAssertEqual(cache.aggregateReads, reads)
        XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W47"), try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W47"))
    }
}
