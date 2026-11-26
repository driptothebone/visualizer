import Foundation

/// Counts accepted connections until their transport is cancelled.
public final class BoundedConnectionSlots {
    private let limit: Int
    private let lock = NSLock()
    private var occupied = 0

    public init(limit: Int) { self.limit = limit }

    public func acquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard occupied < limit else { return false }
        occupied += 1
        return true
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        precondition(occupied > 0)
        occupied -= 1
    }
}
