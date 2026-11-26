/// Main-actor state machine used to coalesce periodic full-scan requests.
/// At most one pass runs at a time; any number of requests received while it
/// runs collapse into one pending rerun.
public struct ScanCoalescingState: Equatable {
    public private(set) var isRunning = false
    public private(set) var rerunRequested = false

    public init() {}

    /// Returns true when the caller should start the scan loop.
    public mutating func request() -> Bool {
        if isRunning {
            rerunRequested = true
            return false
        }
        isRunning = true
        return true
    }

    /// Completes one provider-pair pass. Returns true when one coalesced rerun
    /// should begin immediately, otherwise releases the in-flight slot.
    public mutating func finishPass() -> Bool {
        guard isRunning else { return false }
        if rerunRequested {
            rerunRequested = false
            return true
        }
        isRunning = false
        return false
    }

    public mutating func cancel() {
        isRunning = false
        rerunRequested = false
    }
}
