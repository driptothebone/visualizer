import Foundation
import SQLite3
import ClaudeVisualizerCore

/// Reads Codex's structured goal store (`~/.codex/goals_1.sqlite`, table
/// `thread_goals`) READ-ONLY. Codex keys goals by `thread_id`, which is the
/// Codex session/rollout UUID — so the result joins directly to a Codex
/// `ClaudeSession.id`.
///
/// The DB is WAL-mode and written by the live Codex process, so we open
/// read-only with a short busy timeout and fail soft (never block the UI).
/// Cached by file modification date so we only re-query on change.
@MainActor
enum CodexGoalReader {
    struct Goal {
        let objective: String
        let status: String          // active|paused|blocked|usage_limited|budget_limited|complete
        let updatedAt: Date?
    }

    private static var cache: [String: Goal] = [:]
    private static var cachedSignature: String?

    static var dbPath: String {
        SourceRegistry.current.primary(.codex).root.appendingPathComponent("goals_1.sqlite").path
    }

    /// thread_id (== Codex session id) → Goal. Empty if the DB is absent/locked.
    static func readGoals() -> [String: Goal] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dbPath) else {
            cache = [:]; cachedSignature = nil
            return [:]
        }
        // Signature includes the -wal file so live writes invalidate the cache.
        let signature = [dbPath, dbPath + "-wal"].map { p -> String in
            let attrs = try? fm.attributesOfItem(atPath: p)
            let size = (attrs?[.size] as? Int) ?? 0
            let mod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(size):\(mod)"
        }.joined(separator: "|")
        if signature == cachedSignature { return cache }

        var db: OpaquePointer?
        // URI read-only; immutable=0 so WAL changes are visible.
        let uri = "file:\(dbPath)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return cache   // keep last good data on transient failure
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 800)

        var stmt: OpaquePointer?
        let sql = "SELECT thread_id, objective, status, updated_at_ms FROM thread_goals"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return cache
        }
        defer { sqlite3_finalize(stmt) }

        var result: [String: Goal] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let tidC = sqlite3_column_text(stmt, 0) else { continue }
            let threadId = String(cString: tidC)
            let objective = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let status = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let updatedMs = sqlite3_column_int64(stmt, 3)
            let updatedAt = updatedMs > 0 ? Date(timeIntervalSince1970: Double(updatedMs) / 1000.0) : nil
            result[threadId] = Goal(objective: objective, status: status, updatedAt: updatedAt)
        }

        cache = result
        cachedSignature = signature
        return result
    }
}
