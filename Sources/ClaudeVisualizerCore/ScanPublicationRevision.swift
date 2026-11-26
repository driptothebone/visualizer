/// Monotonic provider-publication identity used to invalidate a fast scan that
/// suspended while a full scan published a newer roster in the same polling
/// lifecycle. Polling generations cover stop/restart; this covers fast/full
/// overlap without conflating the two concerns.
public struct ScanPublicationRevision: Sendable {
    public private(set) var value: UInt64 = 0

    public init() {}

    public func lease() -> UInt64 { value }

    public func permits(_ lease: UInt64) -> Bool {
        lease == value
    }

    public mutating func didPublish() {
        value &+= 1
    }
}
