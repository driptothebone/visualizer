import ClaudeVisualizerCore
import Foundation

/// The P5 usage ledger as the daemon runs it (docs/LINUX-COLLECTOR-PLAN.md, P7).
///
/// Rounds run ONLY on the daemon's serial `collectQueue`, the queue that also
/// runs the session readers. A ledger round holds a POSIX read lock (a guard
/// connection) on every Hermes and OpenCode database it reads
/// (`CollectorLedgerDatabaseMirror`). POSIX locks belong to the process, and
/// closing ANY descriptor of the locked file drops them; P4's readers open
/// the very same files outside SQLite (`CollectorSQLite` samples the header
/// with a `FileHandle`). On one serial queue the two never overlap, so no
/// reader can drop a guard mid-round.
///
/// `close()` ends publication for good: a round under way is cancelled
/// (the Core lanes check between steps) and waited for, and every later
/// round returns without reading or writing. It never waits for a session
/// reader: while one runs, no round is under way.
final class CollectorLedgerLane: @unchecked Sendable {
    struct Status {
        /// The last finished round, nil before the first.
        var outcome: CollectorUsageLedger.RoundOutcome?
        var finishedAt: Date?
        /// When `peer-usage.bin` last matched the ledger (written, or found
        /// byte-identical).
        var publishedAt: Date?
    }

    let ledger: CollectorUsageLedger
    /// Read once per publication, so a changed `peer.share-names` reaches
    /// the next document without a restart. Defaults to the configuration's.
    private let shareNames: () -> Bool
    /// Held for a whole round, and by `close()` once it has cancelled.
    private let roundLock = NSLock()
    private let stateLock = NSLock()
    private var closed = false
    private var current = Status()

    init(_ configuration: CollectorUsageLedger.Configuration, shareNames: (() -> Bool)? = nil) {
        ledger = CollectorUsageLedger(configuration)
        let configured = configuration.shareNames
        self.shareNames = shareNames ?? { configured }
    }

    var usageFactsURL: URL { ledger.usageFactsURL }

    var isClosed: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return closed
    }

    var status: Status {
        stateLock.lock(); defer { stateLock.unlock() }
        return current
    }

    /// One round: fill the ledger, then publish. Nil when the lane is closed
    /// (also when it was closed during the round: a cancelled round publishes
    /// nothing).
    @discardableResult
    func runRound(now: Date = Date()) -> CollectorUsageLedger.RoundOutcome? {
        roundLock.lock(); defer { roundLock.unlock() }
        guard !isClosed else { return nil }
        var outcome = ledger.ingest(now: now, isCancelled: { [weak self] in self?.isClosed ?? true })
        guard !isClosed else { return nil }
        outcome.historyFailure = ledger.refreshHistory(now: now, isCancelled: { [weak self] in self?.isClosed ?? true })
        guard !isClosed else { return nil }
        let configuration = ledger.configuration
        outcome.publication = CollectorUsageLedger.publish(
            ledgerURL: ledger.ledgerURL, fileURL: ledger.usageFactsURL, machineName: configuration.machineName,
            shareNames: shareNames(), refusedNames: CollectorUsageLedger.refusedNames(homeURL: configuration.homeURL),
            selfHostedDefaults: configuration.selfHostedDefaults,
            verifiedBytes: configuration.verifiedBytes, frozenDays: configuration.frozenDays, now: now)
        stateLock.lock()
        current.outcome = outcome
        current.finishedAt = now
        switch outcome.publication {
        case .written, .unchanged: current.publishedAt = now
        case .notPublished: break
        }
        stateLock.unlock()
        return outcome
    }

    /// Cheap trailing-edge poll on the same owner queue. A failed publication
    /// must not wait for the next (much slower) ingestion round to retry.
    func refreshHistory(now: Date = Date()) {
        roundLock.lock(); defer { roundLock.unlock() }
        guard !isClosed else { return }
        let failure = ledger.refreshHistory(now: now, isCancelled: { [weak self] in self?.isClosed ?? true })
        stateLock.lock()
        current.outcome?.historyFailure = failure
        stateLock.unlock()
    }

    /// Cancels a round under way, waits for it, and refuses every later one.
    func close() {
        stateLock.lock(); closed = true; stateLock.unlock()
        roundLock.lock(); roundLock.unlock()
    }
}
