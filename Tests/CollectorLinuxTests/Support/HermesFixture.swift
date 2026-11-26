import Foundation
import XCTest

/// A Hermes home built by the tests: `profiles/<name>/state.db` (and the
/// root's own `state.db` for `default`), in the stock Hermes table shape the
/// Mac scanner reads. Only fixture values.
struct HermesFixture {
    struct Session {
        var id: String
        var title: String? = nil
        var source: String = "cli"
        /// Seconds before `now`.
        var startedAgo: TimeInterval
        var endedAgo: TimeInterval? = nil
        var endReason: String? = nil
        var lastActivityAgo: TimeInterval? = nil
        var activity: String? = nil
        var parent: String? = nil
        var model: String? = nil
        var modelConfig: String? = nil
        var billingProvider: String? = nil
        var billingBaseURL: String? = nil
        var billingMode: String? = nil
        var input = 0
        var output = 0
        var cacheRead = 0
        var cacheWrite = 0
        var cost: Double? = nil
        var messages = 0
        /// `api_call_count`; the message count when not given.
        var calls: Int? = nil
    }

    /// A `session_model_usage` row: the route a session's latest call took.
    struct Usage {
        var session: String
        var model: String?
        var provider: String?
        var baseURL: String?
        var lastSeenAgo: TimeInterval = 10
    }

    static let schema = [
        """
        CREATE TABLE sessions (
            id TEXT PRIMARY KEY, profile_name TEXT, title TEXT, source TEXT,
            started_at REAL NOT NULL, ended_at REAL, end_reason TEXT, last_activity_at REAL,
            last_activity_description TEXT, model TEXT, model_config TEXT,
            billing_provider TEXT, billing_base_url TEXT, billing_mode TEXT,
            api_call_count INTEGER, tool_call_count INTEGER,
            input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER,
            reasoning_tokens INTEGER, estimated_cost_usd REAL, parent_session_id TEXT,
            archived INTEGER NOT NULL DEFAULT 0
        );
        """,
        """
        CREATE TABLE messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT,
            tool_name TEXT, timestamp REAL, compacted INTEGER DEFAULT 0, active INTEGER DEFAULT 1,
            display_kind TEXT
        );
        """,
        "CREATE TABLE gateway_routing (session_key TEXT PRIMARY KEY, entry_json TEXT);",
        """
        CREATE TABLE session_model_usage (
            session_id TEXT, model TEXT, billing_provider TEXT, billing_base_url TEXT,
            billing_mode TEXT, task TEXT, last_seen REAL
        );
        """,
    ]

    let now: Date

    func statements(sessions: [Session], usage: [Usage] = [],
                    routing: [(key: String, session: String, promptTokens: Int?)] = []) -> [String] {
        var sql = Self.schema
        let t = FixtureDatabases.text
        func at(_ ago: TimeInterval?) -> String {
            ago.map { String(now.timeIntervalSince1970 - $0) } ?? "NULL"
        }
        for s in sessions {
            sql.append("""
            INSERT INTO sessions (id, title, source, started_at, ended_at, end_reason, last_activity_at,
                last_activity_description, model, model_config, billing_provider, billing_base_url, billing_mode,
                api_call_count, tool_call_count, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                reasoning_tokens, estimated_cost_usd, parent_session_id)
            VALUES (\(t(s.id)), \(t(s.title)), \(t(s.source)), \(at(s.startedAgo)), \(at(s.endedAgo)), \(t(s.endReason)),
                \(at(s.lastActivityAgo)), \(t(s.activity)), \(t(s.model)), \(t(s.modelConfig)), \(t(s.billingProvider)),
                \(t(s.billingBaseURL)), \(t(s.billingMode)), \(s.calls ?? s.messages), 0, \(s.input), \(s.output), \(s.cacheRead),
                \(s.cacheWrite), 0, \(s.cost.map { String($0) } ?? "NULL"), \(t(s.parent)));
            """)
            for index in 0..<s.messages {
                let role = index % 2 == 0 ? "user" : "assistant"
                sql.append("""
                INSERT INTO messages (session_id, role, content, timestamp)
                VALUES (\(t(s.id)), '\(role)', 'fixture message', \(at(s.startedAgo - Double(index))));
                """)
            }
        }
        for u in usage {
            sql.append("""
            INSERT INTO session_model_usage (session_id, model, billing_provider, billing_base_url, billing_mode, task, last_seen)
            VALUES (\(t(u.session)), \(t(u.model)), \(t(u.provider)), \(t(u.baseURL)), NULL, '', \(at(u.lastSeenAgo)));
            """)
        }
        for r in routing {
            let prompt = r.promptTokens.map { ", \"last_prompt_tokens\": \($0)" } ?? ""
            sql.append("INSERT INTO gateway_routing VALUES (\(t(r.key)), \(t("{\"session_id\": \"\(r.session)\"\(prompt)}")));")
        }
        return sql
    }

    /// Writes `<root>/profiles/<profile>/state.db` and dates it inside the
    /// roster's recent window.
    @discardableResult
    func profile(_ name: String, root: URL, wal: Bool = true, sessions: [Session], usage: [Usage] = [],
                 routing: [(key: String, session: String, promptTokens: Int?)] = [],
                 file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let folder = name == "default" ? root : root.appendingPathComponent("profiles/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = folder.appendingPathComponent("state.db")
        try FixtureDatabases.create(database, wal: wal, statements(sessions: sessions, usage: usage, routing: routing),
                                    file: file, line: line)
        try FixtureDatabases.touch(database, now.addingTimeInterval(-60))
        return database
    }
}
