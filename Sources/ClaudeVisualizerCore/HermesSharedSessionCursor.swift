import Foundation

/// One prepared `HermesSessionReadCursor` batch per profile database
/// generation, shared by the display scan and the weekly turn count (#150
/// round 5). Each used to own a cursor and repeat the same prepare on every
/// stamp change.
///
/// The cursor's own baseline advances once, when a batch is prepared. What a
/// consumer still has to process is kept per consumer, as pending session ids
/// plus a pending full-reconcile flag, until THAT consumer acknowledges the
/// view it processed. A failed payload read in one consumer therefore never
/// consumes changes the other has not processed, and a retry gets the union
/// of everything since its last acknowledgement (a conservative superset:
/// both consumers replace per-session values, they never add deltas).
public final class HermesSharedSessionCursor: @unchecked Sendable {
    public enum Consumer: String, CaseIterable, Sendable {
        case display, weekly
    }
    public struct View: Sendable {
        public let changedIDs: Set<String>
        public let fullReconcile: Bool
        public let sourceGeneration: String
        public let consumer: Consumer
        fileprivate let sequence: Int
        fileprivate let databaseURL: URL
    }
    private struct Pending {
        /// Session id -> sequence of the newest batch that changed it.
        var ids: [String: Int] = [:]
        /// Sequence of the newest full-reconcile batch not yet acknowledged.
        var full: Int?
    }
    private let lock = NSLock()
    private let cursor = HermesSessionReadCursor()
    private var preparedGeneration: String?
    private var sequence = 0
    private var pending: [Consumer: Pending] = [:]
    private var tracked: [Consumer: Set<String>] = [:]
    public init() {}

    /// Batches actually prepared against the database (work counter).
    public var prepareCount: Int { cursor.prepareCount }
    /// Sessions whose expensive message detail projection ran (work counter).
    public var detailProbeCount: Int { cursor.detailProbeCount }
    /// Prepares that re-read the column/table catalogue (work counter).
    public var schemaReadCount: Int { cursor.schemaReadCount }
    public var reconcileDeadline: Date? { cursor.reconcileDeadline }
    public func needsReconcile(at now: Date) -> Bool { cursor.needsReconcile(at: now) }

    /// True when `consumer` has acknowledged everything prepared so far and no
    /// reconcile is due: its cached result for the current stamp is current.
    public func isSettled(_ consumer: Consumer, at now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let state = pending[consumer] ?? Pending()
        return preparedGeneration != nil && state.ids.isEmpty && state.full == nil
            && !cursor.needsReconcile(at: now)
    }

    /// What `consumer` must process for the database's current generation.
    /// Prepares a new batch only when the stamp moved since the last prepared
    /// batch or a reconcile is due; otherwise answers from the pending state.
    /// nil = the source could not be read; nothing is consumed.
    public func view(for consumer: Consumer, databaseURL: URL, now: Date,
                     trackedIDs: Set<String> = [],
                     query: (URL, String) -> String? = { ReadOnlySQLiteQuery.query(databaseURL: $0, sql: $1) }) -> View? {
        lock.lock(); defer { lock.unlock() }
        tracked[consumer] = trackedIDs
        guard let stamp = SourceFileStamp.databaseGeneration(databaseURL) else { return nil }
        if preparedGeneration != stamp || cursor.needsReconcile(at: now) {
            let allTracked = tracked.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            guard let batch = cursor.prepare(databaseURL: databaseURL, now: now,
                                             trackedIDs: allTracked, query: query) else { return nil }
            cursor.commit(batch)
            sequence += 1
            for each in Consumer.allCases {
                var state = pending[each] ?? Pending()
                for id in batch.changedIDs { state.ids[id] = sequence }
                if batch.fullReconcile { state.full = sequence }
                pending[each] = state
            }
            preparedGeneration = batch.sourceGeneration
        }
        guard let preparedGeneration else { return nil }
        let state = pending[consumer] ?? Pending()
        return View(changedIDs: Set(state.ids.keys), fullReconcile: state.full != nil,
                    sourceGeneration: preparedGeneration, consumer: consumer, sequence: sequence,
                    databaseURL: databaseURL)
    }

    /// The consumer processed `view` completely (payload read succeeded and
    /// the source still has `view.sourceGeneration`). Changes from batches
    /// prepared after the view stay pending.
    ///
    /// #199: false (nothing acknowledged) when the consumer's payload was
    /// read through a shared connection that cannot prove, now, that it read
    /// the file the requested path names. The consumer then must not keep
    /// that payload; its connection scope redoes the step per query.
    @discardableResult
    public func acknowledge(_ view: View) -> Bool {
        guard ReadOnlySQLiteQuery.sharedReadsAreProven(databaseURL: view.databaseURL) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard var state = pending[view.consumer] else { return true }
        state.ids = state.ids.filter { $0.value > view.sequence }
        if let full = state.full, full <= view.sequence { state.full = nil }
        pending[view.consumer] = state
        return true
    }
}
