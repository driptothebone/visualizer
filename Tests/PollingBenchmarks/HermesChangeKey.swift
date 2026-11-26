import Foundation
import ClaudeVisualizerCore
import SQLite3
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// #150 round 5: reader CPU while one agent writes. Synthetic stock-shaped
/// Hermes database (237 candidate sessions: 137 open + 100 ended, 9,326
/// messages), 20 rounds 3 s apart with one changed session each (one new
/// message + activity clock). The 60 s reconcile falls on round 20, as live.
/// No installed or provider data is read.
///
/// - before: today's architecture, measured on the trigger-less copy of the
///   same database (the unchanged full-signature path): two cursors, display
///   and weekly, each preparing every generation.
/// - changeKeyTwoCursors: stock schema (trigger + column), still two cursors.
/// - after: stock schema, one shared cursor, display + weekly acknowledge.
func runHermesChangeKeyBenchmark(folder: String) throws {
    let root = URL(fileURLWithPath: folder)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    var results: [[String: Any]] = []
    results.append(try changeKeyScenario(root: root, name: "before", trigger: false, shared: false))
    results.append(try changeKeyScenario(root: root, name: "changeKeyTwoCursors", trigger: true, shared: false))
    results.append(try changeKeyScenario(root: root, name: "after", trigger: true, shared: true))
    let before = results[0]["readerCPUSeconds"] as! Double
    for var result in results {
        result["cpuVersusBefore"] = (result["readerCPUSeconds"] as! Double) / before
        print("HERMES-CHANGE-KEY " + String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    }
}

private func readerCPUSeconds() -> Double {
    var usage = rusage()
    #if canImport(Glibc)
    getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &usage)
    #else
    getrusage(Darwin.RUSAGE_SELF, &usage)
    #endif
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}

private final class ChangeKeyFixture {
    static let candidates = 237, open = 137, messages = 9_326
    let url: URL
    var db: OpaquePointer?
    let now = Date(timeIntervalSince1970: 1_794_312_000)
    init(url: URL, trigger: Bool) throws {
        self.url = url
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { fatalError("fixture open") }
        sql("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE sessions(id TEXT PRIMARY KEY, source TEXT NOT NULL DEFAULT 'cli', title TEXT,
          started_at REAL NOT NULL, last_activity_at REAL, ended_at REAL, end_reason TEXT,
          parent_session_id TEXT, archived INTEGER NOT NULL DEFAULT 0, model TEXT,
          input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, api_call_count INTEGER DEFAULT 0,
          message_count INTEGER DEFAULT 0, transcript_revision INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX idx_sessions_started ON sessions(started_at DESC);
        CREATE TABLE messages(id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL,
          role TEXT NOT NULL, content TEXT, tool_call_id TEXT, tool_calls TEXT, tool_name TEXT,
          timestamp REAL NOT NULL, reasoning TEXT, reasoning_content TEXT, reasoning_details TEXT,
          active INTEGER NOT NULL DEFAULT 1, compacted INTEGER NOT NULL DEFAULT 0, api_content TEXT,
          display_kind TEXT, display_metadata TEXT);
        CREATE INDEX idx_messages_session ON messages(session_id, timestamp);
        CREATE INDEX idx_messages_session_id ON messages(session_id, id);
        CREATE INDEX idx_messages_session_active ON messages(session_id, active, timestamp);
        CREATE TABLE session_model_usage(session_id TEXT NOT NULL, model TEXT NOT NULL,
          billing_provider TEXT NOT NULL DEFAULT '', billing_base_url TEXT NOT NULL DEFAULT '',
          billing_mode TEXT NOT NULL DEFAULT '', task TEXT NOT NULL DEFAULT '',
          api_call_count INTEGER NOT NULL DEFAULT 0, input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0, cache_read_tokens INTEGER NOT NULL DEFAULT 0,
          cache_write_tokens INTEGER NOT NULL DEFAULT 0, reasoning_tokens INTEGER NOT NULL DEFAULT 0,
          estimated_cost_usd REAL NOT NULL DEFAULT 0, actual_cost_usd REAL NOT NULL DEFAULT 0,
          cost_status TEXT, cost_source TEXT, first_seen REAL, last_seen REAL);
        CREATE INDEX idx_session_model_usage_session ON session_model_usage(session_id);
        """)
        if trigger {
            sql("""
            CREATE TRIGGER messages_transcript_revision_update
            AFTER UPDATE OF role, content, api_content, tool_calls, tool_call_id, tool_name, reasoning, reasoning_content,
                reasoning_details ON messages
            BEGIN
                UPDATE sessions SET transcript_revision = transcript_revision + 1 WHERE id = new.session_id;
            END;
            """)
        }
        let padding = String(repeating: "x", count: 180)
        let tools = ["terminal", "read_file", "search_files", "patch"]
        sql("BEGIN")
        var written = 0
        for index in 0..<Self.candidates {
            let activity = now.timeIntervalSince1970 - (index == 0 ? 1 : 3600 + Double(index * 60))
            let ended = index < Self.open ? "NULL" : String(activity + 10)
            sql("INSERT INTO sessions(id,title,started_at,last_activity_at,ended_at,model,input_tokens) VALUES('s\(index)','title \(index)',\(activity - 3000),\(activity),\(ended),'fixture',100); INSERT INTO session_model_usage(session_id,model,input_tokens,first_seen,last_seen) VALUES('s\(index)','fixture',100,\(activity - 3000),\(activity));")
            // 9,326 = 237 * 39 + 83: the first 83 sessions get 40 messages.
            let count = 39 + (index < Self.messages - Self.candidates * 39 ? 1 : 0)
            for message in 0..<count {
                let at = activity - 3000 + Double(message * 60)
                switch message % 3 {
                case 0: sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s\(index)','user','prompt \(message) \(padding)',\(at));")
                case 1: sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s\(index)','assistant','\(padding)\(padding)\(padding)',\(at));")
                default: sql("INSERT INTO messages(session_id,role,content,tool_name,timestamp) VALUES('s\(index)','tool','{\"output\":\"\(padding)\"}','\(tools[message % 4])',\(at));")
                }
                written += 1
            }
        }
        sql("COMMIT")
        precondition(written == Self.messages)
    }
    func sql(_ text: String) {
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { fatalError(String(cString: sqlite3_errmsg(db))) }
    }
    deinit { sqlite3_close(db) }
}

private func changeKeyScenario(root: URL, name: String, trigger: Bool, shared: Bool) throws -> [String: Any] {
    let fixture = try ChangeKeyFixture(url: root.appendingPathComponent("\(name).db"), trigger: trigger)
    var detailRows = 0
    let query: (URL, String) -> String? = { url, sql in
        let result = ReadOnlySQLiteQuery.query(databaseURL: url, sql: sql)
        if sql.contains("[CONTEXT COMPACTION%"), let result,
           let rows = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]] {
            detailRows += rows.count
        }
        return result
    }
    let display = HermesSessionReadCursor(), weekly = HermesSessionReadCursor()
    let sharedCursor = HermesSharedSessionCursor()
    var prepares = 0, reconciles = 0, changed = 0
    func round(_ at: Date) {
        if shared {
            for consumer in HermesSharedSessionCursor.Consumer.allCases {
                guard let view = sharedCursor.view(for: consumer, databaseURL: fixture.url, now: at, query: query) else { fatalError("shared view failed") }
                if consumer == .display { changed += view.changedIDs.count; if view.fullReconcile { reconciles += 1 } }
                sharedCursor.acknowledge(view)
            }
            prepares = sharedCursor.prepareCount
        } else {
            for cursor in [display, weekly] {
                guard let batch = cursor.prepare(databaseURL: fixture.url, now: at, query: query) else { fatalError("prepare failed") }
                if cursor === display { changed += batch.changedIDs.count; if batch.fullReconcile { reconciles += 1 } }
                cursor.commit(batch)
                prepares += 1
            }
        }
    }
    round(fixture.now)                       // initial full pass, not measured
    detailRows = 0; changed = 0; reconciles = 0
    let initialPrepares = prepares
    var cpu = 0.0
    let wall = Date()
    for index in 1...20 {
        let at = fixture.now.addingTimeInterval(Double(index * 3))
        fixture.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s0','assistant','turn \(index)',\(at.timeIntervalSince1970)); UPDATE sessions SET last_activity_at=\(at.timeIntervalSince1970), message_count=message_count+1 WHERE id='s0';")
        let start = readerCPUSeconds()
        round(at)
        cpu += readerCPUSeconds() - start
    }
    return ["scenario": name, "trigger": trigger, "sharedCursor": shared, "rounds": 20,
            "candidates": ChangeKeyFixture.candidates, "messages": ChangeKeyFixture.messages,
            "readerCPUSeconds": cpu, "readerCPUMsPerRound": cpu * 1000 / 20, "wallSeconds": Date().timeIntervalSince(wall),
            "prepares": prepares - initialPrepares, "reconcileRounds": reconciles,
            "detailRows": detailRows, "changedSessionsSeenByDisplay": changed]
}
