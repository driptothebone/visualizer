import Foundation

/// Two-phase source cursor. Reading may prepare a batch, but only a successful
/// dependent transaction may acknowledge it. A rolled-back ledger round reads
/// the same changed sessions again. Each consumer has its own bounded scope.
public final class HermesIncrementalLedgerReader: @unchecked Sendable {
    public static let shared = HermesIncrementalLedgerReader()
    private let lock = NSLock()
    private var cursors: [String: HermesSessionReadCursor] = [:]
    public init() {}
    public struct Read: Sendable {
        public let sweep: HermesLedgerSweep
        fileprivate let batch: HermesSessionReadCursor.Batch?
        fileprivate let scope: String
    }
    public func read(databasePath: String, profileID: String, observedAtMs: Int64,
                     scope: String, caps: HermesLedgerSweepCaps = .default,
                     isCancelled: () -> Bool = { false }) -> Read {
        lock.lock(); let cursor = cursors[scope] ?? HermesSessionReadCursor(); lock.unlock()
        let url = URL(fileURLWithPath: databasePath)
        let batch = cursor.prepare(databaseURL: url, now: Date(timeIntervalSince1970: Double(observedAtMs)/1000), ledgerOnly: true)
        // Unsupported schemas keep the original complete reader's typed
        // degradation/failure semantics. They are never settled by this cursor.
        let ids = batch.flatMap { $0.fullReconcile ? nil : $0.changedIDs }
        let sweep = HermesLedgerSourceReader.sweep(databasePath: databasePath, profileID: profileID,
            observedAtMs: observedAtMs, caps: caps, sessionIDs: ids, isCancelled: isCancelled)
        return Read(sweep: sweep, batch: batch, scope: scope)
    }
    public func needsReconcile(scope: String, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cursors[scope]?.needsReconcile(at: now) ?? false
    }
    public func reconcileDeadline(scope: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return cursors[scope]?.reconcileDeadline
    }
    public func commit(_ read: Read) {
        guard read.sweep.isCommitEligible, let batch = read.batch,
              let path = read.sweep.databasePath,
              SourceFileStamp.databaseGeneration(URL(fileURLWithPath: path)) == batch.sourceGeneration else { return }
        lock.lock(); defer { lock.unlock() }
        if cursors.count >= 1024 { cursors.removeAll() }
        var cursor = cursors[read.scope] ?? HermesSessionReadCursor()
        cursor.commit(batch); cursors[read.scope] = cursor
    }
}
