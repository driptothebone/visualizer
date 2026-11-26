import Foundation

/// #150: counts of the background work that must stay proportional to what
/// changed. A settled Mac (several agents working, nothing else moving) spent
/// ~16% of a core re-reading, re-planning and re-sorting inputs that had not
/// changed. The tests run N unchanged rounds and require each count to stay
/// put, then change one input and require exactly the affected work.
///
/// Process-wide and lock-protected; reading a count is for tests and
/// measurements only, nothing in the app branches on it.
public final class SettledWork: @unchecked Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        /// `UsageLedgerHistoryRebuild.run` went past its fast path.
        case historyRebuildPasses
        /// An unfinished rebuild's cheap look at a source (schema or first
        /// message only, no history read) to see whether it became usable.
        case historyRebuildProbes
        /// The history rebuild read the ledger's Hermes live day facts.
        case historyLiveFactReads
        /// The history rebuild's OpenCode cleanup read the ledger's OpenCode facts.
        case openCodeCleanupReads
        /// A Hermes profile database was read for session attribution.
        case attributionReads
        /// One attribution record or repository name was checked against the
        /// ledger (encoded, hashed and looked up).
        case attributionChecks
        /// A ledger sweep of one Hermes profile database.
        case profileSweeps
        /// A Hermes ledger baseline (cursor) looked up while planning.
        case baselineLookups
        /// An OpenCode ledger sweep.
        case openCodeLedgerSweeps
        /// A top-level ledger write transaction (`BEGIN IMMEDIATE`).
        case ledgerWriteTransactions
        /// A Hermes conversation lineage resolved from scratch.
        case lineageResolves
        /// A delegated-descendant walk computed from scratch.
        case lineageDescendantWalks
        case weeklyFullRecomputes, weeklyDeltaFacts, weeklyAggregateReads, pricingResolutions, historyPublications
        /// #177 C1: a read lifted its window once into a TEMP table
        /// (`UsageLedgerStore.withLiftedWindow`), and how many facts it lifted;
        /// a statement lifted its own facts because no TEMP lift covered it.
        case usageLifts, liftedFacts, inlineLifts
        /// #177 C2: one closed day (or one profile's or self-hosted model's
        /// rows of one day) folded into the persistent day rollups.
        case rollupDaysBuilt
        /// #177 C2: a statement inside a rollup read whose shape no rollup
        /// table serves, so it lifted its facts live (reasons:
        /// `UsageLedgerRollupFallbacks`).
        case rollupLiveFallbacks
        /// #177 C5: the Other Mac listener ran `PeerUsageExchange.projectedWire`.
        case usageProjections
        /// #177 C5: a publisher's new bytes went through the registration
        /// check (`PeerUsageVerifiedBytes.register`, a canonical decode).
        case peerRegistrationChecks
        /// #205: spliced bytes registered on their parts' per-fact verdicts
        /// (no inflate, no full canonical decode).
        case peerRegistrationPrechecks
        /// #205: frozen-days peer usage parts read and encoded from the
        /// ledger (one per changed day or week).
        case peerUsagePartBuilds
        /// #205: `PeerUsageExchange.decode(_:canonical: true)` ran (inflate
        /// and the full canonical decode of a whole peer usage body).
        case peerCanonicalDecodes
    }

    public static let shared = SettledWork()

    private let lock = NSLock()
    private var counts: [Kind: Int] = [:]

    public func add(_ kind: Kind, _ amount: Int = 1) {
        lock.lock(); counts[kind, default: 0] += amount; lock.unlock()
    }

    public func count(_ kind: Kind) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[kind] ?? 0
    }

    public func snapshot() -> [Kind: Int] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    /// The work done since `earlier`, by kind (zero kinds left out).
    public func since(_ earlier: [Kind: Int]) -> [Kind: Int] {
        var delta: [Kind: Int] = [:]
        for (kind, value) in snapshot() where value != (earlier[kind] ?? 0) {
            delta[kind] = value - (earlier[kind] ?? 0)
        }
        return delta
    }
}
