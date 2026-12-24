import ClaudeVisualizerCore
import Dispatch
import Foundation

/// A slow transcript may take longer than a poll interval. Keep at most one
/// read in flight per tool and merge only the tools that actually answered.
/// All mutable state below, including publication, belongs to 'queue'. The
/// readers themselves never run there or on the control or ledger queues.
final class CollectorSessionPoller: @unchecked Sendable {
    private let queue = DispatchQueue(label: "visualizer.collector.sessions", qos: .utility)
    private let work = DispatchGroup()
    private let writer: CollectorStateWriter
    private let collectors: [SessionCollector]
    private let processes: ProcessTable
    private let interval: TimeInterval
    let maximumAge: TimeInterval
    private var observations: [CollectorState.Observation]
    private var busy = Set<Int>()
    private var pendingFlush: DispatchWorkItem?
    private var timer: DispatchSourceTimer?
    private var closed = false

    init(writer: CollectorStateWriter, collectors: [SessionCollector], processes: ProcessTable,
         interval: TimeInterval) {
        self.writer = writer
        self.collectors = collectors
        self.processes = processes
        self.interval = max(1, interval)
        maximumAge = min(DomainTiming.Peer.snapshotStaleAfter, self.interval * 2)
        observations = Array(repeating: .reading, count: collectors.count)
    }

    func start() {
        queue.sync {
            guard !collectors.isEmpty, !closed else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.resume()
            self.timer = timer
            poll()
        }
    }

    func close() {
        queue.sync {
            closed = true
            timer?.cancel()
            timer = nil
            pendingFlush?.cancel()
            pendingFlush = nil
            writer.close()
            // An in-flight T3 lookup may also remember an OpenCode title's
            // origin. Fence those writes before releasing folder ownership.
            for case let named as T3NamedCollector in collectors {
                named.titles.closeProvenance()
            }
        }
    }

    private func poll() {
        guard !closed else { return }
        for index in collectors.indices {
            // Never re-stamp a previous reading as part of a new snapshot.
            observations[index] = .reading
            if !busy.contains(index) { read(index) }
        }
        scheduleFlush()
    }

    private func read(_ index: Int, catchingUp: Bool = false) {
        busy.insert(index)
        work.enter()
        let collector = collectors[index]
        DispatchQueue.global(qos: .utility).async { [self] in
            let started = DispatchTime.now()
            let reading = try? collector.collect(processes: processes, now: Date(),
                                                 isCancelled: { queue.sync { closed } })
            queue.async { [self] in
                defer { work.leave() }
                busy.remove(index)
                guard !closed else { return }
                // A cold scan may have missed multiple ticks. Its process
                // list is old. Catch up once from the saved offsets before
                // declaring this source current, without queuing missed polls.
                if DispatchTime.now() >= started + maximumAge, reading != nil, !catchingUp {
                    read(index, catchingUp: true)
                    return
                }
                // If the catch-up itself took too long, wait for the next
                // regular tick. Never spin on a persistently slow tool.
                let current = DispatchTime.now() < started + maximumAge ? reading : nil
                observations[index] = current.map(CollectorState.Observation.read) ?? .failed
                if busy.isEmpty { flush() } else { scheduleFlush() }
            }
        }
    }

    /// Normally all readers finish together and cause a single write. After
    /// this short grace period the slow ones are explicitly unknown. A timer
    /// firing while *all* readers are blocked is not a new observation.
    private func scheduleFlush() {
        guard pendingFlush == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        pendingFlush = item
        queue.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func flush() {
        pendingFlush?.cancel()
        pendingFlush = nil
        guard !closed, !collectors.isEmpty else { return }
        if busy.count == collectors.count,
           writer.status.state?.readingProviders.count == collectors.count { return }
        writer.publish(observations)
    }

    /// Synchronization for tests. Production never waits on the readers.
    func waitForIdle(timeout: DispatchTime) -> Bool {
        work.wait(timeout: timeout) == .success
    }

    func requestPass(_ done: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            poll()
            work.notify(queue: queue, execute: done)
        }
    }
}
