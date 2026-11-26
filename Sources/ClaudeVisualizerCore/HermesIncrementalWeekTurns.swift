import Foundation

/// Replacement counts, not additive message deltas: compaction can insert old
/// timestamps and synthetic copies. Recount just the changed session using the
/// existing classifier, so replacing/deleting a copy is reversible and exact.
/// #150 round 5: the session cursor is the profile's SHARED cursor (the
/// display scan prepares the same batch); this reader acknowledges only its
/// own view, so either side can fail and retry without losing changes.
public final class HermesIncrementalWeekTurns: @unchecked Sendable {
    private let lock = NSLock()
    private let cursor: HermesSharedSessionCursor
    private var week: Date?
    private var generation: String?
    private var counts: [String: Int] = [:]
    private var total = 0
    public private(set) var sessionReads = 0
    public init(cursor: HermesSharedSessionCursor = HermesSharedSessionCursor()) {
        self.cursor = cursor
    }

    public var reconcileDeadline: Date? {
        lock.lock(); defer { lock.unlock() }
        return cursor.reconcileDeadline
    }

    public func read(databaseURL: URL, weekStart: Date, weekEnd: Date, now: Date,
                     query: (URL, String) -> String? = { ReadOnlySQLiteQuery.query(databaseURL: $0, sql: $1) }) -> Int? {
        lock.lock(); defer { lock.unlock() }
        let stamp = SourceFileStamp.databaseGeneration(databaseURL)
        if week == weekStart, let generation, stamp == generation, cursor.isSettled(.weekly, at: now) {
            return total
        }
        guard let batch = cursor.view(for: .weekly, databaseURL: databaseURL, now: now) else { return nil }
        let full = batch.fullReconcile || week != weekStart
        let ids = batch.changedIDs
        var replacements: [String: Int] = [:]
        if full || !ids.isEmpty {
            let original = HermesSessionRules.weekTurnCandidatesQuery(weekStart: weekStart, weekEnd: weekEnd)
            let sql = full ? original : original.replacingOccurrences(of: "WHERE COALESCE(s.source", with: "WHERE s.id IN (\(HermesSessionReadCursor.sqlList(ids))) AND COALESCE(s.source")
            guard let json = query(databaseURL, sql),
                  let rows = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]], rows.count < 20_000 else { return nil }
            let grouped = Dictionary(grouping: rows) { $0["sessionID"] as? String ?? "" }

            for (id, rows) in grouped {
                guard let data = try? JSONSerialization.data(withJSONObject: rows),
                      let count = HermesSessionRules.weekTurnCount(fromSQLiteJSON: data) else { return nil }
                replacements[id] = count
            }
            sessionReads += full ? grouped.count : ids.count
        }
        guard SourceFileStamp.databaseGeneration(databaseURL) == batch.sourceGeneration,
              // #199: counts read through an unproven shared handle are never kept.
              cursor.acknowledge(batch) else { return nil }
        if full { counts = replacements; total = replacements.values.reduce(0, +) }
        else {
            for id in ids { total -= counts.removeValue(forKey: id) ?? 0 }
            for (id, count) in replacements { counts[id] = count; total += count }
        }
        week = weekStart; generation = batch.sourceGeneration
        return total
    }
}
