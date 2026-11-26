import Foundation

/// Advancement on our clock, not the producer clock. A frozen snapshot cannot
/// stay live forever merely because its exported timestamp was in the future.
public final class DashboardSnapshotFreshness: @unchecked Sendable {
    private let lock = NSLock()
    private var markers: [String: (marker: String, seenAt: Date)] = [:]
    public init() {}
    public func observe(_ key: String, marker: String?, now: Date = Date()) -> Bool {
        guard let marker, !marker.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        if let previous = markers[key], previous.marker == marker {
            return now.timeIntervalSince(previous.seenAt) <= 180
        }
        markers[key] = (marker, now)
        return true
    }
}
