import Foundation

/// #134: a small, lock-protected memo for pure functions whose answer depends
/// only on the key (a pseudonym hash, a projection of unchanged bytes). Past
/// `capacity` the whole memo is dropped and lazily rebuilt (the F-095 rule in
/// `PathResolver`): entries are recomputable, so dropping them is always
/// correct, and the bound keeps a weeks-long run from growing.
public final class BoundedMemo<Key: Hashable, Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Key: Value] = [:]
    public let capacity: Int
    private var hitCount = 0
    private var missCount = 0
    /// Counted for tests and measurements.
    public var hits: Int { lock.lock(); defer { lock.unlock() }; return hitCount }
    public var misses: Int { lock.lock(); defer { lock.unlock() }; return missCount }

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    public func value(for key: Key) -> Value? {
        lock.lock(); defer { lock.unlock() }
        if let value = entries[key] {
            hitCount += 1
            return value
        }
        missCount += 1
        return nil
    }

    public func store(_ value: Value, for key: Key) {
        lock.lock(); defer { lock.unlock() }
        if entries[key] == nil, entries.count >= capacity {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = value
    }

    /// `value(for:)`, else `compute()` stored under `key`.
    public func value(for key: Key, compute: () throws -> Value) rethrows -> Value {
        if let value = value(for: key) { return value }
        let value = try compute()
        store(value, for: key)
        return value
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        hitCount = 0
        missCount = 0
    }
}

/// #134: the bytes-in, bytes-out projections served to polling clients (the
/// web dashboard, the other Mac, Blob World) re-ran their full privacy scrub on
/// every request although `state.json` changes at most every few seconds. A
/// projection is a pure function of the document and its options, so the last
/// few answers are kept and an identical request is answered from them. Only
/// documents up to `maximumInputBytes` are kept, so the memo stays a few MiB.
public enum ProjectionMemoRules {
    public static let capacity = 8
    public static let maximumInputBytes = 2 * 1024 * 1024

    public static func admits(_ input: Data) -> Bool { input.count <= maximumInputBytes }
}
