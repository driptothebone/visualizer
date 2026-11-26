import Foundation
import ClaudeVisualizerCore
import SQLite3
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// #150 round 6: Hermes scan reads with and without one shared read-only
/// connection per scan step, on COPIES of real profile databases.
///
/// `hermes-scope <absolute folder>`: the folder holds `<name>/state.db`
/// copies (make them with `sqlite3 'file:<db>?mode=ro' ".backup <copy>"`).
/// Each copy is copied again into `<folder>/work-<name>.db` (the only file
/// this benchmark writes to). Every round appends one agent turn step to the
/// most recently active session of the working copy, then runs the Core part
/// of a Mac scan step twice on the SAME database state, with independent
/// cursors: once per query (before) and once inside `withConnection` (after).
/// The Core part is the ledger cursor + sweep, the shared session cursor and
/// the weekly count; the app's record read (metadata, detail, leases) is not
/// in Core and is not measured here, so the real saving is larger.
func runHermesConnectionScopeBenchmark(folder: String, rounds: Int = 40) throws {
    let root = URL(fileURLWithPath: folder)
    let names = try FileManager.default.contentsOfDirectory(atPath: folder).sorted().filter {
        FileManager.default.fileExists(atPath: root.appendingPathComponent($0).appendingPathComponent("state.db").path)
    }
    guard !names.isEmpty else { fatalError("no <name>/state.db copies in \(folder)") }
    var totals = ["beforeCPUms": 0.0, "afterCPUms": 0.0]
    for name in names {
        let source = root.appendingPathComponent(name).appendingPathComponent("state.db")
        let work = root.appendingPathComponent("work-\(name).db")
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: work.path + suffix) }
        try FileManager.default.copyItem(at: source, to: work)
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: work.path + suffix) } }
        let writer = ScopeBenchWriter(work)
        let target = writer.text("SELECT id FROM sessions WHERE ended_at IS NULL ORDER BY COALESCE(last_activity_at,started_at) DESC LIMIT 1")
            ?? writer.text("SELECT id FROM sessions ORDER BY COALESCE(last_activity_at,started_at) DESC LIMIT 1")
        let start = Date().addingTimeInterval(-3_600)
        let before = ScopeBenchProfile(url: work, name: name, scoped: false)
        let after = ScopeBenchProfile(url: work, name: name, scoped: true)
        _ = before.round(now: start); _ = after.round(now: start)    // first full pass, not measured
        var cpu = (before: 0.0, after: 0.0)
        for index in 1...rounds {
            let at = start.addingTimeInterval(Double(index) * 3).timeIntervalSince1970
            if let target {
                let id = target.replacingOccurrences(of: "'", with: "''")
                writer.exec("BEGIN; INSERT INTO messages(session_id,role,content,timestamp) VALUES('\(id)','assistant','benchmark turn \(index)',\(at)); INSERT INTO messages(session_id,role,content,tool_name,timestamp) VALUES('\(id)','tool','{}','terminal',\(at)); UPDATE sessions SET last_activity_at=\(at) WHERE id='\(id)'; COMMIT;")
            }
            let now = Date(timeIntervalSince1970: at + 0.5)
            var mark = scopeBenchCPU()
            guard before.round(now: now) else { fatalError("before round failed: \(name) \(index)") }
            cpu.before += scopeBenchCPU() - mark
            mark = scopeBenchCPU()
            guard after.round(now: now) else { fatalError("after round failed: \(name) \(index)") }
            cpu.after += scopeBenchCPU() - mark
        }
        let line: [String: Any] = [
            "profile": name, "rounds": rounds, "changedSessionPerRound": target != nil,
            "beforeCPUms": cpu.before * 1000, "afterCPUms": cpu.after * 1000,
            "beforeMsPerRound": cpu.before * 1000 / Double(rounds), "afterMsPerRound": cpu.after * 1000 / Double(rounds),
            "afterOpens": after.opens, "afterStatements": after.statements,
            "catalogueReadsBefore": before.shared.schemaReadCount, "catalogueReadsAfter": after.shared.schemaReadCount,
        ]
        totals["beforeCPUms", default: 0] += cpu.before * 1000
        totals["afterCPUms", default: 0] += cpu.after * 1000
        print("HERMES-SCOPE " + String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), as: UTF8.self))
    }
    totals["afterVersusBefore"] = (totals["afterCPUms"] ?? 0) / max(totals["beforeCPUms"] ?? 1, 0.001)
    print("HERMES-SCOPE-TOTAL " + String(decoding: try JSONSerialization.data(withJSONObject: totals, options: [.sortedKeys]), as: UTF8.self))
}

private func scopeBenchCPU() -> Double {
    var usage = rusage()
    #if canImport(Glibc)
    getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &usage)
    #else
    getrusage(RUSAGE_SELF, &usage)
    #endif
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}

/// The Core reads of one profile's scan step, as the Mac service runs them.
private final class ScopeBenchProfile {
    let url: URL, name: String, scoped: Bool
    let shared = HermesSharedSessionCursor()
    lazy var weekly = HermesIncrementalWeekTurns(cursor: shared)
    let ledger = HermesIncrementalLedgerReader()
    var ledgerGeneration: String?
    var tracked: Set<String> = []
    var opens = 0, statements = 0
    init(url: URL, name: String, scoped: Bool) { self.url = url; self.name = name; self.scoped = scoped }

    private func step<T>(_ body: () -> T) -> T {
        guard scoped else { return body() }
        return ReadOnlySQLiteQuery.withConnection(databaseURL: url) { connection in
            defer { opens += connection.opens; statements += connection.statements }
            return body()
        }
    }

    func round(now: Date) -> Bool {
        let records: Bool = step {
            let stamp = SourceFileStamp.databaseGeneration(url)
            if ledgerGeneration != stamp || ledger.needsReconcile(scope: name, now: now) {
                let read = ledger.read(databasePath: url.path, profileID: name,
                                       observedAtMs: Int64((now.timeIntervalSince1970 * 1000).rounded()), scope: name)
                if read.sweep.origin == .fresh { ledger.commit(read); ledgerGeneration = stamp }
            }
            guard let view = shared.view(for: .display, databaseURL: url, now: now, trackedIDs: tracked) else { return false }
            shared.acknowledge(view)
            tracked.formUnion(view.changedIDs)
            return true
        }
        guard records else { return false }
        let weekStart = WeeklyCalendar.mondayWeekStart(containing: now)
        let weekEnd = WeeklyCalendar.mondayWeekStart(containing: weekStart.addingTimeInterval(8 * 86_400))
        return step { weekly.read(databaseURL: url, weekStart: weekStart, weekEnd: weekEnd, now: now) } != nil
    }
}

private final class ScopeBenchWriter {
    var db: OpaquePointer?
    init(_ url: URL) {
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { fatalError("benchmark copy open failed") }
        exec("PRAGMA journal_mode=WAL;")
    }
    func exec(_ sql: String) {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { fatalError(String(cString: sqlite3_errmsg(db))) }
    }
    func text(_ sql: String) -> String? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
    }
    deinit { sqlite3_close(db) }
}
