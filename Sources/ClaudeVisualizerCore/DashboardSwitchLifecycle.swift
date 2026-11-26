import Foundation

/// Explicit consent for an in-process listener. The old connect-only switch
/// cannot authorize binding a port, even when it was persisted as true.
public final class DashboardSwitchLifecycle {
    public static let key = "webDashboardServingEnabled"
    public static let oldConnectOnlyKey = "serviceDashboardEnabled"
    public enum State: Equatable {
        case stopped, ready, unavailable(String)
    }
    public private(set) var enabled: Bool
    public private(set) var state: State = .stopped
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.removeObject(forKey: Self.oldConnectOnlyKey)
        enabled = defaults.bool(forKey: Self.key)
    }

    public func reconcile(start: () -> State, stop: () -> Void) {
        if enabled {
            if state != .ready { state = start() }
        } else {
            stop()
            state = .stopped
        }
    }

    public func setEnabled(_ value: Bool, start: () -> State, stop: () -> Void) {
        guard value != enabled else { return }
        enabled = value
        defaults.set(value, forKey: Self.key)
        reconcile(start: start, stop: stop)
    }

    public func shutdown(stop: () -> Void) {
        stop()
        state = .stopped
    }
}
