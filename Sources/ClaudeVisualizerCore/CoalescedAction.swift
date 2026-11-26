import Foundation

/// Runs the latest requested action after a fixed window. Repeated requests
/// replace the action without extending the deadline or creating more tasks.
@MainActor
public final class CoalescedAction {
    private let delayNanoseconds: UInt64
    private var task: Task<Void, Never>?
    private var pending: (() -> Void)?

    public init(delay: TimeInterval) {
        precondition(delay.isFinite && delay >= 0 && delay <= 86_400)
        delayNanoseconds = UInt64(delay * 1_000_000_000)
    }

    public func schedule(_ action: @escaping () -> Void) {
        pending = action
        guard task == nil else { return }
        let delay = delayNanoseconds
        task = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delay) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            let action = self.pending
            self.pending = nil
            self.task = nil
            action?()
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        pending = nil
    }
}
