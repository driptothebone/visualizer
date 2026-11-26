import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore

/// #150 round 5: the cheap stock Hermes change key and the shared cursor.
/// The fixture is the stock schema subset the cursor reads, with Hermes' own
/// `messages_transcript_revision_update` trigger and message indexes copied
/// verbatim (hermes_state_common.py). `trigger: false` / `revisionColumn:
/// false` build the same database without them (the fail-closed full path).
final class HermesChangeKeyRound5Tests: XCTestCase {
    final class StockFixture {
        let root: URL
        let url: URL
        var db: OpaquePointer?
        let now = Date(timeIntervalSince1970: 1_794_700_000)
        let sessions: Int
        static let trigger = """
        CREATE TRIGGER IF NOT EXISTS messages_transcript_revision_update
        AFTER UPDATE OF role, content, api_content, tool_calls, tool_call_id, tool_name, reasoning, reasoning_content,
            reasoning_details ON messages
        BEGIN
            UPDATE sessions SET transcript_revision = transcript_revision + 1 WHERE id = new.session_id;
        END;
        """

        init(sessions: Int = 40, messagesPerSession: Int = 6, trigger: Bool = true,
             revisionColumn: Bool = true, name: String = "state.db", root existing: URL? = nil) throws {
            self.sessions = sessions
            root = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("vz150r5-\(UUID())")
            url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw NSError(domain: "fixture", code: 1) }
            try sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE sessions(id TEXT PRIMARY KEY, source TEXT NOT NULL DEFAULT 'cli', title TEXT,
              started_at REAL NOT NULL, last_activity_at REAL, ended_at REAL, end_reason TEXT,
              parent_session_id TEXT, archived INTEGER NOT NULL DEFAULT 0, model TEXT,
              input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, api_call_count INTEGER DEFAULT 0,
              message_count INTEGER DEFAULT 0\(revisionColumn ? ", transcript_revision INTEGER NOT NULL DEFAULT 0" : ""));
            CREATE TABLE messages(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL REFERENCES sessions(id),
              role TEXT NOT NULL, content TEXT, tool_call_id TEXT, tool_calls TEXT, tool_name TEXT,
              timestamp REAL NOT NULL, reasoning TEXT, reasoning_content TEXT, reasoning_details TEXT,
              active INTEGER NOT NULL DEFAULT 1, compacted INTEGER NOT NULL DEFAULT 0, api_content TEXT,
              display_kind TEXT, display_metadata TEXT);
            CREATE INDEX IF NOT EXISTS idx_messages_session ON messages(session_id, timestamp);
            CREATE INDEX IF NOT EXISTS idx_messages_session_id ON messages(session_id, id);
            CREATE INDEX IF NOT EXISTS idx_messages_session_active ON messages(session_id, active, timestamp);
            CREATE TABLE session_model_usage(session_id TEXT NOT NULL, model TEXT NOT NULL,
              billing_provider TEXT NOT NULL DEFAULT '', billing_base_url TEXT NOT NULL DEFAULT '',
              billing_mode TEXT NOT NULL DEFAULT '', task TEXT NOT NULL DEFAULT '',
              api_call_count INTEGER NOT NULL DEFAULT 0, input_tokens INTEGER NOT NULL DEFAULT 0,
              output_tokens INTEGER NOT NULL DEFAULT 0, cache_read_tokens INTEGER NOT NULL DEFAULT 0,
              cache_write_tokens INTEGER NOT NULL DEFAULT 0, reasoning_tokens INTEGER NOT NULL DEFAULT 0,
              estimated_cost_usd REAL NOT NULL DEFAULT 0, actual_cost_usd REAL NOT NULL DEFAULT 0,
              cost_status TEXT, cost_source TEXT, first_seen REAL, last_seen REAL);
            CREATE INDEX IF NOT EXISTS idx_session_model_usage_session ON session_model_usage(session_id);
            """)
            if trigger {
                try sql(revisionColumn ? Self.trigger
                        : Self.trigger.replacingOccurrences(of: "transcript_revision = transcript_revision + 1", with: "title = title"))
            }
            try sql("BEGIN")
            for index in 0..<sessions {
                let activity = now.timeIntervalSince1970 - (index == 0 ? 1 : 3600 + Double(index))
                let ended = index == 0 ? "NULL" : String(activity + 10)
                try sql("INSERT INTO sessions(id,title,started_at,last_activity_at,ended_at,model,input_tokens) VALUES('s\(index)','title\(index)',\(activity - 600),\(activity),\(ended),'fixture',100); INSERT INTO session_model_usage(session_id,model,input_tokens,first_seen,last_seen) VALUES('s\(index)','fixture',100,\(activity - 600),\(activity));")
                for message in 0..<messagesPerSession {
                    let at = activity - 600 + Double(message * 10)
                    switch message % 3 {
                    case 0: try sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s\(index)','user','real prompt \(message)',\(at));")
                    case 1: try sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s\(index)','assistant','answer',\(at));")
                    default: try sql("INSERT INTO messages(session_id,role,content,tool_name,timestamp) VALUES('s\(index)','tool','{}','terminal',\(at));")
                    }
                }
            }
            try sql("COMMIT")
        }
        func sql(_ text: String) throws {
            guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "fixture", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
            }
        }
        func scalar(_ text: String) -> Int64? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return sqlite3_column_int64(statement, 0)
        }
        /// Identity-swap tests need a genuinely closed single-file database,
        /// not a WAL database whose sidecars may survive sqlite3_close on macOS.
        func closeAsPlainRollbackDatabase() throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA journal_mode=DELETE;", -1, &statement, nil) == SQLITE_OK else {
                throw NSError(domain: "fixture", code: 3)
            }
            let status = sqlite3_step(statement)
            let mode = sqlite3_column_text(statement, 0).map { String(cString: $0) }
            sqlite3_finalize(statement)
            guard status == SQLITE_ROW, mode == "delete" else {
                throw NSError(domain: "fixture", code: 4)
            }
            guard sqlite3_close(db) == SQLITE_OK else { throw NSError(domain: "fixture", code: 5) }
            db = nil
            // Apple's SQLite can leave stale shared memory after leaving WAL.
            // Only remove it after verifying DELETE mode and closing the writer.
            let shm = url.path + "-shm"
            if FileManager.default.fileExists(atPath: shm) {
                try FileManager.default.removeItem(atPath: shm)
            }
        }
        func close() { sqlite3_close(db); db = nil }
        deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: root) }
    }

    /// Counts the expensive detail projection's SQL: rows of every statement
    /// that carries the compaction LIKE (inline signature or detail pass).
    final class QueryCounter: @unchecked Sendable {
        var detailRows = 0
        var detailStatements = 0
        var triggerLookups = 0
        var fail: (String) -> Bool = { _ in false }
        func query(_ url: URL, _ sql: String) -> String? {
            if fail(sql) { return nil }
            let result = ReadOnlySQLiteQuery.query(databaseURL: url, sql: sql)
            if sql.contains("sqlite_master WHERE type='trigger'") { triggerLookups += 1 }
            if sql.contains("[CONTEXT COMPACTION%"), let result,
               let rows = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]] {
                detailStatements += 1
                detailRows += rows.count
            }
            return result
        }
    }

    private func committed(_ cursor: HermesSessionReadCursor, _ f: StockFixture, at offset: Double,
                           counter: QueryCounter? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> HermesSessionReadCursor.Batch {
        let batch = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(offset),
                                                 query: { counter?.query($0, $1) ?? ReadOnlySQLiteQuery.query(databaseURL: $0, sql: $1) }),
                                  file: file, line: line)
        cursor.commit(batch)
        return batch
    }

    // MARK: - Work counts

    func testOneChangedSessionPerRoundProbesOneDetailNotAllCandidates() throws {
        let f = try StockFixture(sessions: 60)
        let cursor = HermesSessionReadCursor(), counter = QueryCounter()
        let initial = try committed(cursor, f, at: 0, counter: counter)
        XCTAssertTrue(initial.usesChangeKey)
        XCTAssertEqual(initial.detailProbes, 60, "the first pass is the full exact reconcile")
        for round in 1...20 {
            let at = f.now.timeIntervalSince1970 + Double(round)
            try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s0','assistant','turn \(round)',\(at)); UPDATE sessions SET last_activity_at=\(at) WHERE id='s0';")
            counter.detailRows = 0
            let batch = try committed(cursor, f, at: Double(round), counter: counter)
            XCTAssertTrue(batch.usesChangeKey)
            XCTAssertFalse(batch.fullReconcile)
            XCTAssertEqual(batch.changedIDs, ["s0"], "round \(round)")
            XCTAssertEqual(batch.detailProbes, 1, "the expensive projection runs for the one changed session, round \(round)")
            XCTAssertEqual(counter.detailRows, 1, "rows returned by the detail SQL, round \(round)")
        }
        XCTAssertEqual(counter.triggerLookups, 1, "support is detected once per database generation")
    }

    func testRotatingChangedSessionProbesItAndOneFollowUpOnly() throws {
        let f = try StockFixture(sessions: 30)
        let cursor = HermesSessionReadCursor()
        _ = try committed(cursor, f, at: 0)
        for round in 1...20 {
            let id = "s\(round % 30)", at = f.now.timeIntervalSince1970 + Double(round)
            try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('\(id)','assistant','turn',\(at));")
            let batch = try committed(cursor, f, at: Double(round))
            XCTAssertEqual(batch.changedIDs, [id], "round \(round)")
            XCTAssertEqual(batch.detailProbes, round == 1 ? 1 : 2, "the changed session plus the previous round's follow-up")
        }
    }

    func testWithoutTheTriggerEveryRoundKeepsTheOldFullSignaturePath() throws {
        for (trigger, column) in [(false, true), (true, false), (false, false)] {
            let f = try StockFixture(sessions: 25, trigger: trigger, revisionColumn: column)
            let cursor = HermesSessionReadCursor(), counter = QueryCounter()
            _ = try committed(cursor, f, at: 0, counter: counter)
            for round in 1...5 {
                let at = f.now.timeIntervalSince1970 + Double(round)
                try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s0','assistant','turn',\(at));")
                counter.detailRows = 0
                let batch = try committed(cursor, f, at: Double(round), counter: counter)
                XCTAssertFalse(batch.usesChangeKey, "trigger \(trigger) column \(column)")
                XCTAssertEqual(batch.changedIDs, ["s0"])
                XCTAssertEqual(batch.detailProbes, 25, "fail closed: every visible candidate's detail, as before")
                XCTAssertEqual(counter.detailRows, 25)
            }
        }
    }

    func testSupportIsDetectedAgainOnlyWhenTheSchemaGenerationMoves() throws {
        let f = try StockFixture(sessions: 5)
        let cursor = HermesSessionReadCursor(), counter = QueryCounter()
        _ = try committed(cursor, f, at: 0, counter: counter)
        for round in 1...5 {
            try f.sql("UPDATE sessions SET input_tokens=input_tokens+1 WHERE id='s0';")
            _ = try committed(cursor, f, at: Double(round), counter: counter)
        }
        XCTAssertEqual(counter.triggerLookups, 1)
        try f.sql("DROP TRIGGER messages_transcript_revision_update;")
        let dropped = try committed(cursor, f, at: 6, counter: counter)
        XCTAssertEqual(counter.triggerLookups, 2)
        XCTAssertTrue(dropped.fullReconcile, "a schema change is a full pass")
        XCTAssertFalse(dropped.usesChangeKey, "a dropped trigger falls back to the full signature")
        try f.sql(StockFixture.trigger)
        let restored = try committed(cursor, f, at: 7, counter: counter)
        XCTAssertTrue(restored.fullReconcile)
        XCTAssertTrue(restored.usesChangeKey)
    }

    func testChangeKeySubqueriesReadOnlyStockIndexes() throws {
        let f = try StockFixture(sessions: 3)
        var statement: OpaquePointer?
        let sql = "EXPLAIN QUERY PLAN SELECT s.id, \(HermesSessionReadCursor.changeKeyProjection) FROM sessions s"
        XCTAssertEqual(sqlite3_prepare_v2(f.db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var details: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { details.append(String(cString: sqlite3_column_text(statement, 3))) }
        let messageSteps = details.filter { $0.contains("messages") }
        XCTAssertEqual(messageSteps.count, 3, details.joined(separator: "\n"))
        XCTAssertTrue(messageSteps.allSatisfy { $0.contains("COVERING INDEX") || $0.contains("USING INDEX") }, details.joined(separator: "\n"))
    }

    // MARK: - Correctness on the stock schema (and the same cases without it)

    private func assertDetected(_ mutation: String, expect ids: Set<String>, trigger: Bool = true,
                                messagesPerSession: Int = 6, setup: String? = nil,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let f = try StockFixture(sessions: 12, messagesPerSession: messagesPerSession, trigger: trigger)
        if let setup { try f.sql(setup) }
        let cursor = HermesSessionReadCursor()
        _ = try committed(cursor, f, at: 0, file: file, line: line)
        let quiet = try committed(cursor, f, at: 1, file: file, line: line)
        XCTAssertEqual(quiet.changedIDs, [], file: file, line: line)
        try f.sql(mutation)
        let batch = try committed(cursor, f, at: 2, file: file, line: line)
        XCTAssertFalse(batch.fullReconcile, file: file, line: line)
        XCTAssertEqual(batch.usesChangeKey, trigger, file: file, line: line)
        XCTAssertEqual(batch.changedIDs, ids, mutation, file: file, line: line)
        let settled = try committed(cursor, f, at: 3, file: file, line: line)
        XCTAssertEqual(settled.changedIDs, [], "a detected change is not reported twice", file: file, line: line)
    }

    func testInPlaceContentEditWithoutAnyClockChangeIsDetectedThroughTheRevision() throws {
        let f = try StockFixture(sessions: 12)
        let cursor = HermesSessionReadCursor()
        _ = try committed(cursor, f, at: 0)
        let before = try XCTUnwrap(f.scalar("SELECT transcript_revision FROM sessions WHERE id='s4'"))
        let clocks = try XCTUnwrap(f.scalar("SELECT COUNT(*) FROM messages WHERE session_id='s4'"))
        try f.sql("UPDATE messages SET content='[System note: synthetic]' WHERE id=(SELECT MIN(id) FROM messages WHERE session_id='s4' AND role='user');")
        XCTAssertEqual(f.scalar("SELECT transcript_revision FROM sessions WHERE id='s4'"), before + 1, "stock trigger")
        XCTAssertEqual(f.scalar("SELECT COUNT(*) FROM messages WHERE session_id='s4'"), clocks)
        let batch = try committed(cursor, f, at: 1)
        XCTAssertTrue(batch.usesChangeKey)
        XCTAssertEqual(batch.changedIDs, ["s4"])
        XCTAssertEqual(batch.detailProbes, 1)
        for trigger in [true, false] {
            try assertDetected("UPDATE messages SET content='rewritten' WHERE id=(SELECT MIN(id) FROM messages WHERE session_id='s4');",
                               expect: ["s4"], trigger: trigger)
            try assertDetected("UPDATE messages SET tool_name='search' WHERE session_id='s5' AND role='tool';",
                               expect: ["s5"], trigger: trigger)
        }
    }

    func testAppendDeleteArchiveTruncateReappendAreDetectedWithAndWithoutTheTrigger() throws {
        for trigger in [true, false] {
            // Append with a historical timestamp and no clock change.
            try assertDetected("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s7','user','late',1);",
                               expect: ["s7"], trigger: trigger)
            // Delete a non-newest row: the total count moves.
            try assertDetected("DELETE FROM messages WHERE id=(SELECT MIN(id) FROM messages WHERE session_id='s3');",
                               expect: ["s3"], trigger: trigger)
            // Archive/compaction (Hermes' _ARCHIVE_ACTIVE_SQL), then its summary row.
            try assertDetected("UPDATE messages SET active = 0, compacted = 1 WHERE session_id = 's2' AND active = 1;",
                               expect: ["s2"], trigger: trigger)
            try assertDetected("UPDATE messages SET active = 0, compacted = 1 WHERE session_id = 's2' AND active = 1; INSERT INTO messages(session_id,role,content,timestamp) VALUES('s2','user','[CONTEXT COMPACTION] summary',\(Date().timeIntervalSince1970));",
                               expect: ["s2"], trigger: trigger)
            // Rewind (active=0, compacted=0) of the newest rows.
            try assertDetected("UPDATE messages SET active = 0, compacted = 0 WHERE session_id = 's6' AND id >= (SELECT MAX(id) FROM messages WHERE session_id='s6');",
                               expect: ["s6"], trigger: trigger)
            // Truncate and re-append the same number of rows: count equal, highest id moves.
            try assertDetected("""
                DELETE FROM messages WHERE session_id='s8';
                INSERT INTO messages(session_id,role,content,timestamp) VALUES('s8','user','a',1),('s8','assistant','b',2),('s8','tool','{}',3),('s8','user','c',4),('s8','assistant','d',5),('s8','tool','{}',6);
                """, expect: ["s8"], trigger: trigger)
            // A new session and an ended session.
            try assertDetected("INSERT INTO sessions(id,title,started_at,last_activity_at) VALUES('fresh','new',1,1); INSERT INTO messages(session_id,role,content,timestamp) VALUES('fresh','user','hello',1);",
                               expect: ["fresh"], trigger: trigger)
            try assertDetected("UPDATE sessions SET ended_at=\(Date().timeIntervalSince1970), end_reason='user_exit' WHERE id='s0';",
                               expect: ["s0"], trigger: trigger)
        }
    }

    func testHermesPostTurnDisplayKindStampIsProbedOnTheNextPrepare() throws {
        // tui_gateway/prompt_turn.py stamps display_kind on the turn's user row
        // after the flush. That UPDATE OF display_kind is outside the trigger.
        let f = try StockFixture(sessions: 12)
        let cursor = HermesSessionReadCursor()
        _ = try committed(cursor, f, at: 0)
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s3','user','continue the goal',\(f.now.timeIntervalSince1970));")
        XCTAssertEqual(try committed(cursor, f, at: 1).changedIDs, ["s3"])
        let revision = f.scalar("SELECT transcript_revision FROM sessions WHERE id='s3'")
        try f.sql("UPDATE messages SET display_kind='goal', display_metadata='{}' WHERE id=(SELECT MAX(id) FROM messages WHERE session_id='s3');")
        XCTAssertEqual(f.scalar("SELECT transcript_revision FROM sessions WHERE id='s3'"), revision, "the stamp does not bump the revision")
        let stamped = try committed(cursor, f, at: 2)
        XCTAssertEqual(stamped.changedIDs, ["s3"], "the follow-up probe sees the stamped kind")
        XCTAssertEqual(stamped.detailProbes, 1)
        // Any later key-less edit is still caught by the full 60 s reconcile.
        try f.sql("UPDATE messages SET display_kind=NULL WHERE id=(SELECT MAX(id) FROM messages WHERE session_id='s3');")
        _ = try committed(cursor, f, at: 3)
        XCTAssertTrue(cursor.needsReconcile(at: f.now.addingTimeInterval(61)))
        let reconciled = try committed(cursor, f, at: 61)
        XCTAssertTrue(reconciled.fullReconcile)
        XCTAssertTrue(reconciled.changedIDs.contains("s3"))
        XCTAssertEqual(reconciled.detailProbes, 12, "the reconcile is the full exact path")
    }

    func testDatabaseReplacementIsAFullPass() throws {
        let f = try StockFixture(sessions: 12)
        let cursor = HermesSessionReadCursor()
        _ = try committed(cursor, f, at: 0)
        // Same root: keep the replacement alive so its deinit cannot remove it early.
        let replacement = try StockFixture(sessions: 12, name: "replacement.db", root: f.root)
        try withExtendedLifetime(replacement) {
            try replacement.sql("UPDATE messages SET content='other machine' WHERE session_id='s1';")
            replacement.close()
            f.close()
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: f.url.path + suffix) }
            XCTAssertEqual(rename(replacement.url.path, f.url.path), 0)
            // Hermes holds the replaced database open (a live WAL), as before.
            XCTAssertEqual(sqlite3_open(f.url.path, &f.db), SQLITE_OK)
            XCTAssertEqual(f.scalar("SELECT COUNT(*) FROM sessions"), 12)
            let batch = try committed(cursor, f, at: 1)
            XCTAssertTrue(batch.fullReconcile, "a new file identity is a full pass")
            XCTAssertTrue(batch.usesChangeKey)
            XCTAssertTrue(batch.changedIDs.contains("s1"))
        }
    }

    func testReadFailureIsUnknownAndTheSameChangeIsRetried() throws {
        let f = try StockFixture(sessions: 12)
        let cursor = HermesSessionReadCursor(), counter = QueryCounter()
        _ = try committed(cursor, f, at: 0)
        try f.sql("UPDATE messages SET content='edited' WHERE id=(SELECT MIN(id) FROM messages WHERE session_id='s9');")
        counter.fail = { $0.contains("[CONTEXT COMPACTION%") }
        XCTAssertNil(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(1), query: counter.query),
                     "a failed detail pass is no batch, never a partial one")
        counter.fail = { _ in false }
        let retry = try committed(cursor, f, at: 2, counter: counter)
        XCTAssertEqual(retry.changedIDs, ["s9"])
    }

    // MARK: - Shared cursor: display + weekly

    private func display(_ cursor: HermesSharedSessionCursor, _ f: StockFixture, at offset: Double,
                         acknowledge: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws -> HermesSharedSessionCursor.View {
        let view = try XCTUnwrap(cursor.view(for: .display, databaseURL: f.url, now: f.now.addingTimeInterval(offset)), file: file, line: line)
        if acknowledge { cursor.acknowledge(view) }
        return view
    }

    private func fullWeek(_ f: StockFixture, _ start: Date, _ end: Date) throws -> Int? {
        let json = try XCTUnwrap(ReadOnlySQLiteQuery.query(databaseURL: f.url, sql: HermesSessionRules.weekTurnCandidatesQuery(weekStart: start, weekEnd: end)))
        return HermesSessionRules.weekTurnCount(fromSQLiteJSON: Data(json.utf8))
    }

    func testDisplayAndWeeklyPrepareOncePerGeneration() throws {
        for trigger in [true, false] {
            let f = try StockFixture(sessions: 40, trigger: trigger)
            let shared = HermesSharedSessionCursor()
            let weekly = HermesIncrementalWeekTurns(cursor: shared)
            let start = WeeklyCalendar.mondayWeekStart(containing: f.now)
            let end = WeeklyCalendar.mondayWeekStart(containing: start.addingTimeInterval(8 * 86_400))
            for round in 0...20 {
                if round > 0 {
                    let at = f.now.timeIntervalSince1970 + Double(round)
                    try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s0','user','prompt \(round)',\(at)); UPDATE sessions SET last_activity_at=\(at) WHERE id='s0';")
                }
                let before = shared.prepareCount
                let view = try display(shared, f, at: Double(round))
                XCTAssertEqual(view.changedIDs, round == 0 ? Set((0..<40).map { "s\($0)" }) : ["s0"])
                let count = weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(Double(round)))
                XCTAssertEqual(count, try fullWeek(f, start, end), "round \(round)")
                XCTAssertEqual(shared.prepareCount - before, 1, "display + weekly prepare once per generation, round \(round)")
                // Unchanged stamp: neither consumer prepares again.
                _ = try display(shared, f, at: Double(round) + 0.5)
                _ = weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(Double(round) + 0.5))
                XCTAssertEqual(shared.prepareCount - before, 1)
            }
            if trigger { XCTAssertEqual(shared.detailProbeCount, 40 + 20, "one probe per changed session after the first pass") }
            else { XCTAssertEqual(shared.detailProbeCount, 40 * 21, "fallback: every candidate every generation") }
        }
    }

    func testOneConsumerFailureDoesNotConsumeTheOtherConsumersChanges() throws {
        let f = try StockFixture(sessions: 12)
        let shared = HermesSharedSessionCursor()
        let weekly = HermesIncrementalWeekTurns(cursor: shared)
        let start = WeeklyCalendar.mondayWeekStart(containing: f.now)
        let end = WeeklyCalendar.mondayWeekStart(containing: start.addingTimeInterval(8 * 86_400))
        _ = try display(shared, f, at: 0)
        XCTAssertNotNil(weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now))

        // Display fails after the batch was prepared (payload read failed).
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s3','user','third',\(f.now.timeIntervalSince1970 + 1));")
        let failed = try display(shared, f, at: 1, acknowledge: false)
        XCTAssertEqual(failed.changedIDs, ["s3"])
        XCTAssertEqual(weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(1)), try fullWeek(f, start, end))
        XCTAssertFalse(shared.isSettled(.display, at: f.now.addingTimeInterval(1)), "weekly's acknowledgement is not display's")
        XCTAssertTrue(shared.isSettled(.weekly, at: f.now.addingTimeInterval(1)))

        // Another change lands before display retries: it gets both.
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s5','user','fifth',\(f.now.timeIntervalSince1970 + 2));")
        XCTAssertEqual(try display(shared, f, at: 2).changedIDs, ["s3", "s5"])
        XCTAssertTrue(shared.isSettled(.display, at: f.now.addingTimeInterval(2)))

        // Weekly fails (read failure -> unknown) after display consumed the next change.
        try f.sql("UPDATE messages SET content='[System note: synthetic]' WHERE id=(SELECT MAX(id) FROM messages WHERE session_id='s5');")
        XCTAssertNil(weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(3), query: { _, _ in nil }))
        XCTAssertEqual(try display(shared, f, at: 3).changedIDs, ["s5"])
        XCTAssertFalse(shared.isSettled(.weekly, at: f.now.addingTimeInterval(3)))
        XCTAssertEqual(weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(3)), try fullWeek(f, start, end),
                       "the retry recounts the change display already acknowledged")
        XCTAssertTrue(shared.isSettled(.weekly, at: f.now.addingTimeInterval(3)))
    }

    func testAcknowledgingAnOlderViewKeepsNewerChangesPending() throws {
        let f = try StockFixture(sessions: 12)
        let shared = HermesSharedSessionCursor()
        _ = try display(shared, f, at: 0)
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s1','user','one',1);")
        let older = try display(shared, f, at: 1, acknowledge: false)
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s1','user','two',2); INSERT INTO messages(session_id,role,content,timestamp) VALUES('s2','user','two',2);")
        // Weekly (or any later caller) prepares the newer generation first.
        XCTAssertNotNil(shared.view(for: .weekly, databaseURL: f.url, now: f.now.addingTimeInterval(2)))
        shared.acknowledge(older)
        let newer = try display(shared, f, at: 2)
        XCTAssertEqual(newer.changedIDs, ["s1", "s2"], "s1 changed again after the older view")
    }

    // #150 round 5 review pass 1: a weekly-only failure must recover exactly,
    // and the display's 60 s full reconcile must reach the weekly consumer in
    // the same generation (no second prepare, no stale historical count left
    // for a separate weekly clock). Portable twin of the Mac scanner lifecycle
    // test testDesynchronizedWeeklyCursorReconcilesWithoutFurtherWrites.
    func testFailedWeeklyConsumerThenDisplayFullReconcileCountsExactlyAtOnce() throws {
        for trigger in [true, false] {
            let f = try StockFixture(sessions: 3, trigger: trigger)
            let at = f.now.timeIntervalSince1970
            try f.sql("INSERT INTO sessions(id,source,started_at,ended_at,archived) VALUES ('history','cli',\(at-1000),\(at-500),1); INSERT INTO messages(id,session_id,role,content,timestamp,display_kind) VALUES (9001,'history','user','first',\(at-900),NULL),(9002,'history','user','second',\(at-800),NULL),(9003,'history','user','unavailable',\(at-700),X'00');")
            let shared = HermesSharedSessionCursor()
            let weekly = HermesIncrementalWeekTurns(cursor: shared)
            let start = WeeklyCalendar.mondayWeekStart(containing: f.now)
            let end = WeeklyCalendar.mondayWeekStart(containing: start.addingTimeInterval(8 * 86_400))
            func read(_ offset: Double) -> Int? {
                weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: f.now.addingTimeInterval(offset))
            }
            // t=0: display succeeds, the weekly decode of the malformed row fails.
            _ = try display(shared, f, at: 0)
            XCTAssertNil(read(0), "weekly-only decode failure is unknown, never a number (trigger \(trigger))")
            XCTAssertFalse(shared.isSettled(.weekly, at: f.now))
            XCTAssertTrue(shared.isSettled(.display, at: f.now), "display acknowledged its own view")
            // t=3: the row is repaired; the weekly retry recounts exactly.
            try f.sql("UPDATE messages SET role='assistant' WHERE id=9003;")
            _ = try display(shared, f, at: 3)
            XCTAssertEqual(read(3), try fullWeek(f, start, end))
            // t=6: a historical row is deleted; display consumes it, weekly is not read this round.
            try f.sql("DELETE FROM messages WHERE id=9001;")
            _ = try display(shared, f, at: 6)
            // The display's reconcile falls due; weekly reads right after it.
            let reconcileAt = try XCTUnwrap(shared.reconcileDeadline)
            let due = try XCTUnwrap(shared.view(for: .display, databaseURL: f.url, now: reconcileAt))
            XCTAssertTrue(due.fullReconcile)
            shared.acknowledge(due)
            let prepares = shared.prepareCount
            let reads = weekly.sessionReads
            let exact = try fullWeek(f, start, end)
            XCTAssertEqual(weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: reconcileAt), exact,
                           "the deletion is counted at the display's reconcile (trigger \(trigger))")
            XCTAssertEqual(shared.prepareCount, prepares, "weekly reuses the display's batch; no second prepare")
            XCTAssertGreaterThan(weekly.sessionReads, reads, "weekly ran its own full recount")
            XCTAssertTrue(shared.isSettled(.weekly, at: reconcileAt))
            // Settled: later scans neither prepare nor change the answer.
            let base = reconcileAt.timeIntervalSince(f.now)
            for offset in [0.0, 3, 57] {
                XCTAssertEqual(read(base + offset), exact)
            }
            XCTAssertEqual(shared.prepareCount, prepares)
        }
    }

    func testWeekRolloverAndReconcileRecountTheWholeWeek() throws {
        let f = try StockFixture(sessions: 12)
        let shared = HermesSharedSessionCursor()
        let weekly = HermesIncrementalWeekTurns(cursor: shared)
        let start = WeeklyCalendar.mondayWeekStart(containing: f.now)
        let end = WeeklyCalendar.mondayWeekStart(containing: start.addingTimeInterval(8 * 86_400))
        let nextEnd = WeeklyCalendar.mondayWeekStart(containing: end.addingTimeInterval(8 * 86_400))
        func week(_ from: Date, _ to: Date, _ offset: Double) -> Int? {
            weekly.read(databaseURL: f.url, weekStart: from, weekEnd: to, now: f.now.addingTimeInterval(offset))
        }
        _ = try display(shared, f, at: 0)
        let thisWeek = try XCTUnwrap(week(start, end, 0))
        XCTAssertEqual(thisWeek, try fullWeek(f, start, end))
        XCTAssertGreaterThan(thisWeek, 1)
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s2','user','next week',\(end.timeIntervalSince1970 + 60));")
        _ = try display(shared, f, at: 1)
        XCTAssertEqual(week(end, nextEnd, 1), 1, "a new week replaces the counts; it never adds to last week's")
        XCTAssertEqual(try fullWeek(f, end, nextEnd), 1)

        // An unrelated write spends s2's follow-up probe; then a key-less
        // display_kind stamp lands. The display's 60 s reconcile finds it and
        // leaves weekly's own full pass pending.
        try f.sql("UPDATE sessions SET input_tokens=input_tokens+1 WHERE id='s7';")
        _ = try display(shared, f, at: 2)
        XCTAssertEqual(week(end, nextEnd, 2), 1)
        try f.sql("UPDATE messages SET display_kind='goal' WHERE session_id='s2' AND content='next week';")
        _ = try display(shared, f, at: 3)
        _ = week(end, nextEnd, 3)
        let reconcileAt = try XCTUnwrap(shared.reconcileDeadline)
        let reconcile = try XCTUnwrap(shared.view(for: .display, databaseURL: f.url, now: reconcileAt))
        XCTAssertTrue(reconcile.fullReconcile)
        shared.acknowledge(reconcile)
        XCTAssertFalse(shared.isSettled(.weekly, at: reconcileAt), "display's reconcile leaves weekly's full pass pending")
        XCTAssertEqual(weekly.read(databaseURL: f.url, weekStart: end, weekEnd: nextEnd, now: reconcileAt), 0,
                       "the stamped goal turn is synthetic")
        XCTAssertEqual(try fullWeek(f, end, nextEnd), 0)
        XCTAssertTrue(shared.isSettled(.weekly, at: reconcileAt))
    }
}
