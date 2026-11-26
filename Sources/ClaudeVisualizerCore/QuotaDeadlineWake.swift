import Foundation

/// #134: sleeps once to the next quota display deadline
/// (`QuotaDisplayDeadlines`), calls `fire`, then plans again for the one after.
///
/// This is the verdict clock a retained quota reading needs when scans stop
/// notifying for unchanged limits: nothing is armed while no deadline is
/// pending, nothing repeats on a fixed interval, and re-planning the same
/// deadline leaves the sleeping task alone, so calling `refresh()` from every
/// scan costs one comparison. A deadline that has passed is never waited for.
@MainActor
public final class QuotaDeadlineWake {
    public typealias Sleep = (Date) async throws -> Void

    private let now: () -> Date
    private let sleepUntil: Sleep
    private let nextDeadline: (Date) -> Date?
    private let fire: () -> Void
    private var task: Task<Void, Never>?

    /// The deadline the armed task sleeps to, nil when none is pending.
    public private(set) var armedFor: Date?
    /// How many times `fire` ran.
    public private(set) var wakeCount = 0

    /// - Parameters:
    ///   - nextDeadline: the first instant strictly after the given time at
    ///     which anything shown changes, nil when nothing is pending.
    ///   - fire: publishes one invalidation (the views re-read their clock).
    public init(now: @escaping () -> Date = { Date() },
                sleepUntil: @escaping Sleep = { deadline in
                    try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                },
                nextDeadline: @escaping (Date) -> Date?,
                fire: @escaping () -> Void) {
        self.now = now
        self.sleepUntil = sleepUntil
        self.nextDeadline = nextDeadline
        self.fire = fire
    }

    /// Re-plans from the current inputs. Safe to call as often as scans run.
    public func refresh() {
        let time = now()
        if let deadline = armedFor, deadline <= time {
            // A scan can reach the main actor before the due sleeper does.
            // Serve its invalidation before searching strictly after `time`.
            task?.cancel()
            wake(for: deadline)
        } else {
            plan(after: time)
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        armedFor = nil
    }

    private func plan(after time: Date) {
        guard let next = nextDeadline(time) else { cancel(); return }
        if armedFor == next { return }
        task?.cancel()
        armedFor = next
        let sleep = sleepUntil
        task = Task { [weak self] in
            do { try await sleep(next) } catch { return }
            self?.wake(for: next)
        }
    }

    private func wake(for deadline: Date) {
        // A re-plan to another deadline (or a cancel) made this wake stale.
        guard armedFor == deadline else { return }
        armedFor = nil
        task = nil
        wakeCount += 1
        fire()
        // Never plan from before the deadline just served: a timer that
        // returns early must not find the same deadline pending again.
        plan(after: max(now(), deadline))
    }

    /// Test support: returns once the currently armed task has finished (its
    /// wake has run). The task it plans next is not waited for.
    func settled() async {
        if let current = task { await current.value }
    }
}
