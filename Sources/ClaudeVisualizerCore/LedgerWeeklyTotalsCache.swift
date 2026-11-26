import Foundation

/// Commit callbacks can be coalesced or duplicated. Aggregate once for each
/// successfully read ledger generation/week, not once for each scan/callback.
/// Failures and racing reads never mark a generation settled.
public final class LedgerWeeklyTotalsCache: @unchecked Sendable {
    private let lock = NSLock()
    private struct Key: Equatable {
        let path: String
        let generation: String
        let week: String
        let installationID: String?
        let priceVersion: String
    }
    private var key: Key?
    private var values: [SessionProvider: LedgerWeeklyTotals.Value] = [:]
    public private(set) var aggregateReads = 0
    public init() {}
    public func read(store: UsageLedgerStore, weekKey: String, installationID: String? = nil) throws -> [SessionProvider: LedgerWeeklyTotals.Value] {
        lock.lock(); defer { lock.unlock() }
        let url = URL(fileURLWithPath: store.path)
        let before = SourceFileStamp.databaseGeneration(url)
        // File stamps cannot identify uncommitted pages on this connection.
        // Never reuse or publish transaction-local observations across rollback.
        let candidate = store.isAutocommitting ? before.map {
            Key(path: store.path, generation: $0, week: weekKey, installationID: installationID, priceVersion: store.weeklyProjectionVersion())
        } : nil
        if let candidate, key == candidate { return values }
        let fresh = try store.readWeeklyMaterialization(weekKey: weekKey, installationID: installationID)
        if let candidate, before == SourceFileStamp.databaseGeneration(url) { key = candidate; values = fresh }
        return fresh
    }
}
