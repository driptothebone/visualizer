import Foundation

/// #150: the conversation lineage of one Hermes records array, computed once.
///
/// The Mac's Hermes scan reads a profile's records again only when its
/// `state.db` stamp moves; an unchanged database hands every 3-second scan the
/// SAME array. The lineage rules were still re-run on it from scratch for every
/// row, several times per row: `conversationRecords`, two `childSubagents`
/// walks, the weekly ledger's activity check and `profileRows` each resolved
/// the whole profile again, and every `subagentDescendants` pass re-sorted all
/// records. On a busy Mac that was a third of the settled scan CPU
/// (`subagentDescendants`, `conversationRecords`, `resolve`, the sorts and the
/// record copies they make).
///
/// The answers are pure functions of the array, so they are kept with it. An
/// array is recognised with `==`, whose first check is buffer identity: the
/// scan's reused array is found in O(1); an array that was rebuilt with equal
/// content still matches (in O(n)); any changed record is a different key.
final class HermesRecordLineage: @unchecked Sendable {
    typealias Record = HermesSessionRules.SessionRecord

    let records: [Record]
    private let lock = NSLock()
    private var groupsByProfile: [String: [HermesConversationRules.Group]] = [:]
    private var segmentsBySelection: [String: Set<String>] = [:]
    private var descendantsBySelection: [String: [Record]] = [:]
    private var conversationBySelection: [String: [Record]] = [:]
    private var firstByIDStorage: [String: Record]?
    private var byStartStorage: [Record]?

    init(records: [Record]) {
        self.records = records
    }

    /// Computes outside the lock (a computation may ask this lineage for
    /// another answer), then keeps the first answer stored.
    private func memoized<Key: Hashable, Value>(
        _ table: ReferenceWritableKeyPath<HermesRecordLineage, [Key: Value]>,
        _ key: Key,
        _ compute: () -> Value
    ) -> Value {
        lock.lock()
        if let value = self[keyPath: table][key] { lock.unlock(); return value }
        lock.unlock()
        let value = compute()
        lock.lock(); defer { lock.unlock() }
        if let raced = self[keyPath: table][key] { return raced }
        self[keyPath: table][key] = value
        return value
    }

    /// The first record per id, the rule every lineage walk uses.
    var firstByID: [String: Record] {
        lock.lock()
        if let value = firstByIDStorage { lock.unlock(); return value }
        lock.unlock()
        let value = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        lock.lock(); defer { lock.unlock() }
        if firstByIDStorage == nil { firstByIDStorage = value }
        return firstByIDStorage!
    }

    /// Every record in start order, sorted once (each descendant pass used to
    /// sort the whole array again).
    var byStart: [Record] {
        lock.lock()
        if let value = byStartStorage { lock.unlock(); return value }
        lock.unlock()
        let value = records.sorted(by: { $0.startedAt < $1.startedAt })
        lock.lock(); defer { lock.unlock() }
        if byStartStorage == nil { byStartStorage = value }
        return byStartStorage!
    }

    func groups(profileName: String) -> [HermesConversationRules.Group] {
        memoized(\.groupsByProfile, profileName) {
            HermesConversationRules.resolveUncached(profileName: profileName, records: records)
        }
    }

    func segmentIDs(selectedSessionID: String) -> Set<String> {
        memoized(\.segmentsBySelection, selectedSessionID) {
            HermesSessionRules.conversationSegmentIDsUncached(selectedSessionID: selectedSessionID, lineage: self)
        }
    }

    func descendants(selectedSessionID: String) -> [Record] {
        memoized(\.descendantsBySelection, selectedSessionID) {
            HermesSessionRules.subagentDescendantsUncached(selectedSessionID: selectedSessionID, lineage: self)
        }
    }

    func conversation(selectedSessionID: String) -> [Record] {
        memoized(\.conversationBySelection, selectedSessionID) {
            let segments = segmentIDs(selectedSessionID: selectedSessionID)
            let children = Set(descendants(selectedSessionID: selectedSessionID).map(\.id))
            return records.filter { segments.contains($0.id) || children.contains($0.id) }
        }
    }
}

/// The last few records arrays' lineages, least recently used dropped first.
/// Bounded by entries and by the records they hold together, so changed
/// databases (a new array every scan) cannot grow it.
final class HermesLineageMemo: @unchecked Sendable {
    static let shared = HermesLineageMemo()

    let maximumEntries: Int
    let maximumRecords: Int
    private let lock = NSLock()
    private var entries: [HermesRecordLineage] = []
    private var heldRecords = 0
    private var buildCount = 0
    private var hitCount = 0

    init(maximumEntries: Int = 64, maximumRecords: Int = 50_000) {
        self.maximumEntries = maximumEntries
        self.maximumRecords = maximumRecords
    }

    /// Counted for tests and measurements.
    var builds: Int { lock.lock(); defer { lock.unlock() }; return buildCount }
    var hits: Int { lock.lock(); defer { lock.unlock() }; return hitCount }

    func lineage(for records: [HermesSessionRules.SessionRecord]) -> HermesRecordLineage {
        lock.lock(); defer { lock.unlock() }
        if let index = entries.lastIndex(where: { $0.records.count == records.count && $0.records == records }) {
            let found = entries.remove(at: index)
            entries.append(found)
            hitCount += 1
            return found
        }
        let made = HermesRecordLineage(records: records)
        buildCount += 1
        // An array larger than the whole bound is answered but never kept.
        guard records.count <= maximumRecords else { return made }
        entries.append(made)
        heldRecords += records.count
        while entries.count > maximumEntries || heldRecords > maximumRecords {
            heldRecords -= entries.removeFirst().records.count
        }
        return made
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        heldRecords = 0
    }
}
