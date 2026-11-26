import ClaudeVisualizerCore
import Crypto
import Foundation
import Glibc
import SQLite3
import XCTest

/// A tool home built for the usage-ledger tests (P5): Claude Code and Codex
/// transcripts, Hermes profile databases and an OpenCode database, all made
/// here with the SQLite C API and plain file writes, in a private temporary
/// folder. Every value is synthetic. Timestamps are relative to `now`, so the
/// ledger lanes' recent-day windows always cover them.
struct UsageFixtureHome {
    /// The model no price list carries: its facts must stay unpriced.
    static let unpricedModel = "fixture-unpriced-model"

    /// The clock every fixture uses unless a test names its own: noon of one
    /// fixed accounting (New York) day. The samples reach back an hour and tests
    /// run rounds up to a few hours on, all inside that day (#167).
    static let defaultNow = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(12 * 3600)

    let root: URL
    let home: URL
    let dataDirectory: URL
    let now: Date

    // #167: a wall-clock default silently split fixtures across New York days
    // near midnight, changing fact counts and money allocation between controls.
    // Tests that need the real clock (the daemon's own rounds) pass `Date()`.
    init(now: Date = UsageFixtureHome.defaultNow) throws {
        root = try LinuxFixtures.temporaryFolder()
        home = root.appendingPathComponent("home", isDirectory: true)
        dataDirectory = root.appendingPathComponent("data", isDirectory: true)
        self.now = now
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    var nowSeconds: Double { now.timeIntervalSince1970.rounded(.down) }

    /// `HERMES_HOME` (to `agentHome`) and `CLAUDE_CONFIG_DIR` (to
    /// `transcriptHome`); no `XDG_*` or `CODEX_HOME`: Codex and OpenCode are
    /// found at their conventional places under `home`.
    var environment: [String: String] {
        ["HERMES_HOME": agentHome.path, "CLAUDE_CONFIG_DIR": transcriptHome.path]
    }

    // MARK: Claude Code and Codex transcripts

    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    static func jsonLine(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func assistantLine(id: String, model: String, at date: Date, input: Int, cacheWrite: Int,
                                cacheRead: Int, output: Int, session: String) -> [String: Any] {
        let usage: [String: Any] = ["input_tokens": input, "cache_creation_input_tokens": cacheWrite,
                                    "cache_read_input_tokens": cacheRead, "output_tokens": output]
        let message: [String: Any] = ["id": id, "model": model, "role": "assistant", "type": "message",
                                      "usage": usage, "content": [["type": "text", "text": "ok"]]]
        return ["type": "assistant", "timestamp": iso(date), "cwd": "/srv/accounts/fixture/alpha",
                "message": message, "sessionId": session]
    }

    /// Claude Code's config folder, named through `CLAUDE_CONFIG_DIR`.
    var transcriptHome: URL { home.appendingPathComponent("claude-config", isDirectory: true) }

    var transcriptFile: URL {
        transcriptHome.appendingPathComponent("projects/-srv-accounts-fixture-alpha/11111111-aaaa-4bbb-8ccc-000000000001.jsonl")
    }

    /// Two Claude responses (a price-listed model unless one is named).
    func writeClaude(extraOutput: Int = 0, model: String = "claude-opus-5-5") throws {
        let session = "11111111-aaaa-4bbb-8ccc-000000000001"
        var lines = [
            Self.assistantLine(id: "msg_fixture_1", model: model, at: now.addingTimeInterval(-900),
                                 input: 1_200, cacheWrite: 300, cacheRead: 4_000, output: 450, session: session),
            Self.assistantLine(id: "msg_fixture_2", model: model, at: now.addingTimeInterval(-600),
                                 input: 700, cacheWrite: 0, cacheRead: 0, output: 90, session: session),
        ]
        if extraOutput > 0 {
            lines.append(Self.assistantLine(id: "msg_fixture_3", model: model, at: now.addingTimeInterval(-60),
                                              input: 500, cacheWrite: 0, cacheRead: 1_000, output: extraOutput, session: session))
        }
        try write(lines.map(Self.jsonLine).joined(separator: "\n") + "\n", to: transcriptFile)
    }

    var codexRollout: URL {
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: now)
        let folder = String(format: "%04d/%02d/%02d", parts.year!, parts.month!, parts.day!)
        return home.appendingPathComponent(".codex/sessions/\(folder)/rollout-2026-11-12T08-00-00-22222222-aaaa-4bbb-8ccc-000000000002.jsonl")
    }

    func writeCodex(model: String = "gpt-5.2-codex") throws {
        let lines: [[String: Any]] = [
            ["timestamp": Self.iso(now.addingTimeInterval(-1_200)), "type": "session_meta",
             "payload": ["id": "22222222-aaaa-4bbb-8ccc-000000000002", "model": model,
                         "cwd": "/srv/accounts/fixture/beta"]],
            ["timestamp": Self.iso(now.addingTimeInterval(-1_100)), "type": "event_msg",
             "payload": ["type": "token_count",
                         "info": ["total_token_usage": ["input_tokens": 2_000, "cached_input_tokens": 500,
                                                        "output_tokens": 300, "total_tokens": 2_300]]]],
        ]
        try write(lines.map(Self.jsonLine).joined(separator: "\n") + "\n", to: codexRollout)
    }

    // MARK: Hermes and OpenCode databases

    static let profileSchema = """
    CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT NOT NULL DEFAULT 'cli', parent_session_id TEXT,
      started_at REAL NOT NULL, archived INTEGER NOT NULL DEFAULT 0, billing_provider TEXT, billing_base_url TEXT,
      billing_mode TEXT, api_call_count INTEGER DEFAULT 0, tool_call_count INTEGER DEFAULT 0,
      input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0,
      cache_write_tokens INTEGER DEFAULT 0, reasoning_tokens INTEGER DEFAULT 0, estimated_cost_usd REAL,
      actual_cost_usd REAL, cost_status TEXT, cost_source TEXT, title TEXT);
    CREATE TABLE session_model_usage (session_id TEXT NOT NULL, model TEXT NOT NULL,
      billing_provider TEXT NOT NULL DEFAULT '', billing_base_url TEXT NOT NULL DEFAULT '',
      billing_mode TEXT NOT NULL DEFAULT '', task TEXT NOT NULL DEFAULT '',
      api_call_count INTEGER NOT NULL DEFAULT 0, input_tokens INTEGER NOT NULL DEFAULT 0,
      output_tokens INTEGER NOT NULL DEFAULT 0, cache_read_tokens INTEGER NOT NULL DEFAULT 0,
      cache_write_tokens INTEGER NOT NULL DEFAULT 0, reasoning_tokens INTEGER NOT NULL DEFAULT 0,
      estimated_cost_usd REAL NOT NULL DEFAULT 0, actual_cost_usd REAL NOT NULL DEFAULT 0,
      cost_status TEXT, cost_source TEXT, first_seen REAL, last_seen REAL,
      PRIMARY KEY (session_id, model, billing_provider, billing_base_url, billing_mode, task));
    CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL,
      content TEXT, timestamp REAL NOT NULL);
    """

    /// Hermes' home, named through `HERMES_HOME` (see `environment`).
    var agentHome: URL { home.appendingPathComponent("agent-home", isDirectory: true) }

    func profileDatabase(profile: String) -> URL {
        agentHome.appendingPathComponent("profiles/\(profile)/state.db")
    }

    /// One session per route: a metered API call with a provider-reported
    /// cost, a subscription call, and a call with no route evidence and an
    /// unpriced model.
    func profileRows(prefix: String) -> String {
        let start = nowSeconds - 1_800, last = nowSeconds - 300
        return """
        INSERT INTO sessions (id, started_at) VALUES ('\(prefix)-api', \(start)), ('\(prefix)-sub', \(start)), ('\(prefix)-none', \(start));
        INSERT INTO session_model_usage (session_id, model, billing_provider, billing_base_url, billing_mode, api_call_count,
          input_tokens, output_tokens, actual_cost_usd, cost_status, cost_source, first_seen, last_seen) VALUES
          ('\(prefix)-api', 'deepseek-chat', 'openrouter', 'https://openrouter.ai/api/v1', '', 2, 3000, 400, 0.0125, 'actual', 'provider', \(start), \(last)),
          ('\(prefix)-sub', 'gpt-5.2-codex', 'openai-codex', 'https://chatgpt.com/backend-api/codex', 'subscription_included', 1, 1500, 200, 0, 'included', 'none', \(start), \(last)),
          ('\(prefix)-none', '\(Self.unpricedModel)', '', '', '', 1, 800, 50, 0, 'unknown', 'none', \(start), \(last));
        """
    }

    /// A rollback-journal database (Hermes' default before WAL): read in place.
    func writeHermes(profile: String) throws {
        try Self.sql(profileDatabase(profile: profile), Self.profileSchema + profileRows(prefix: profile))
    }

    /// The default Hermes home's database (`state.db` in the home itself).
    var defaultHermesDatabase: URL { agentHome.appendingPathComponent("state.db") }

    /// A WAL database closed cleanly: no `-wal`, no `-shm` beside it. The
    /// default Hermes home is `profile: nil`.
    func writeClosedWALHermes(profile: String?) throws {
        let file = profile.map { profileDatabase(profile: $0) } ?? defaultHermesDatabase
        let profile = profile ?? "default"
        try Self.sql(file, "PRAGMA journal_mode=WAL;" + Self.profileSchema + profileRows(prefix: profile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-wal"), "fixture: a clean close removes the WAL")
    }

    var openCodeDatabase: URL { home.appendingPathComponent(".local/share/opencode/opencode.db") }

    func writeOpenCode(wal: Bool = false) throws {
        let ms = Int64(nowSeconds * 1000)
        func message(_ id: String, provider: String, model: String, input: Int, output: Int, at: Int64) -> String {
            let data = #"{"id":"\#(id)","role":"assistant","providerID":"\#(provider)","modelID":"\#(model)","cost":0,"tokens":{"input":\#(input),"output":\#(output),"reasoning":0,"cache":{"read":0,"write":0}}}"#
            return "('\(id)','oc-session-1',\(at),\(at),'\(data)')"
        }
        try Self.sql(openCodeDatabase, (wal ? "PRAGMA journal_mode=WAL;" : "") + """
        CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, time_archived INTEGER);
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
        INSERT INTO session (id, time_created, time_updated) VALUES ('oc-session-1', \(ms - 3_600_000), \(ms - 1_000));
        INSERT INTO message VALUES \(message("oc-m-1", provider: "openai", model: "gpt-5.2-codex", input: 2_200, output: 210, at: ms - 2_000)),
          \(message("oc-m-2", provider: "deepseek", model: Self.unpricedModel, input: 900, output: 40, at: ms - 1_500));
        """)
    }

    // MARK: Helpers

    func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    static func sql(_ file: URL, _ sql: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &error)
        let message = error.map { String(cString: $0) } ?? "sqlite"
        sqlite3_free(error)
        guard rc == SQLITE_OK else { throw NSError(domain: message, code: Int(rc)) }
    }

    /// Every file under `url` with its size, modification time, inode and
    /// content digest: equal before and after means nothing was added,
    /// removed, rewritten or touched.
    static func stamp(_ url: URL) -> [String: String] {
        var result: [String: String] = [:]
        guard let walker = FileManager.default.enumerator(atPath: url.path) else { return result }
        while let relative = walker.nextObject() as? String {
            let path = url.appendingPathComponent(relative).path
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            var line = "mode=\(info.st_mode) size=\(info.st_size) ino=\(info.st_ino) mtime=\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec)"
            if (info.st_mode & S_IFMT) == S_IFREG, let data = FileManager.default.contents(atPath: path) {
                line += " sha=" + LinuxFixtures.hex(SHA256.hash(data: data))
            }
            result[relative] = line
        }
        return result
    }
}
