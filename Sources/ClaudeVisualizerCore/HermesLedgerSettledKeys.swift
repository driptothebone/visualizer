import Foundation

/// #150: Hermes ledger keys already planned against their stored baseline for
/// exactly the row a sweep returns.
///
/// A working agent moves its profile's `state.db` every round, so the ledger
/// sweeps that profile every round, and planning looked up the baseline of
/// EVERY row (thousands of sessions and per-model rows) to find the one or two
/// that grew. A row is remembered with its counters and source-schema epoch
/// once this process wrote its baseline, or planned it and found nothing to
/// write (no growth, no regression, same epoch). The same row against the same
/// baseline plans nothing again, so it is now skipped before the lookup.
///
/// Safe by construction: the baseline lives in the ledger, not here. A row
/// skipped by mistake is planned the next time it changes, against the stored
/// baseline, so its whole delta is still published once; nothing is lost or
/// counted twice. Entries are learned only after the round's commit landed
/// (`Batch.commit()`), scoped to one ledger file, installation and profile,
/// in memory only (every launch plans every row once), and bounded.
public final class HermesLedgerSettledKeys: @unchecked Sendable {
    struct Entry: Equatable {
        let basis: UsageLedgerCursorBasis
        let schemaEpoch: String
    }

    public static let shared = HermesLedgerSettledKeys()
    /// Rows kept across all scopes; past it everything is dropped and relearned.
    public static let capacity = 50_000

    private let lock = NSLock()
    private var scopes: [String: [String: Entry]] = [:]
    private var held = 0

    public init() {}

    func isSettled(scope: String, cursorID: String, basis: UsageLedgerCursorBasis, schemaEpoch: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return scopes[scope]?[cursorID] == Entry(basis: basis, schemaEpoch: schemaEpoch)
    }

    func record(scope: String, _ entries: [String: Entry]) {
        guard !entries.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var table = scopes[scope] ?? [:]
        let before = table.count
        table.merge(entries) { _, learned in learned }
        held += table.count - before
        scopes[scope] = table
        if held > Self.capacity {
            scopes.removeAll()
            held = 0
        }
    }

    /// The rows kept for one scope (tests).
    public func count(scope: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return scopes[scope]?.count ?? 0
    }

    /// One profile's planning pass: answers from what is already settled and
    /// collects what this pass learns, kept only by `commit()`.
    public func batch(scope: String) -> Batch { Batch(owner: self, scope: scope) }

    public final class Batch: @unchecked Sendable {
        private let owner: HermesLedgerSettledKeys
        public let scope: String
        private var learned: [String: Entry] = [:]
        /// Rows skipped without a baseline lookup in this pass.
        public private(set) var skipped = 0

        init(owner: HermesLedgerSettledKeys, scope: String) {
            self.owner = owner
            self.scope = scope
        }

        func isSettled(cursorID: String, basis: UsageLedgerCursorBasis, schemaEpoch: String) -> Bool {
            guard owner.isSettled(scope: scope, cursorID: cursorID, basis: basis, schemaEpoch: schemaEpoch) else {
                return false
            }
            skipped += 1
            return true
        }

        /// After this pass's commit, the ledger's baseline for `cursorID` is
        /// exactly `basis` under `schemaEpoch`.
        func learn(cursorID: String, basis: UsageLedgerCursorBasis, schemaEpoch: String) {
            learned[cursorID] = Entry(basis: basis, schemaEpoch: schemaEpoch)
        }

        /// Call only once the transaction holding this pass has committed.
        public func commit() {
            owner.record(scope: scope, learned)
            learned = [:]
        }
    }
}
