import ClaudeVisualizerCore
import Foundation

/// Runs the injected collectors and writes `state.json` atomically (a
/// temporary file in the same private folder, then a rename), owner-only, so
/// the Other Mac listener never serves a half-written document.
///
/// With no collectors there is nothing to report: no file is written, and a
/// leftover from an earlier run is removed, so the listener answers 503
/// ("state file is missing") instead of serving old sessions as current. A
/// collector that throws is named in `unreadProviders` (P1's contract).
public final class CollectorStateWriter: @unchecked Sendable {
    public let stateURL: URL
    private let machineName: String?
    private let collectors: [SessionCollector]
    private let processes: ProcessTable
    private let lock = NSLock()
    /// Held for the whole of every publication (the file write or removal and
    /// the status it records) and by `close()`, so once `close()` returns no
    /// later pass can touch the file.
    private let publishLock = NSLock()
    private var closed = false
    private var last: CollectorState?
    private var lastWrite: Date?
    private var lastProblem: String?

    public init(stateURL: URL, machineName: String?, collectors: [SessionCollector], processes: ProcessTable) {
        self.stateURL = stateURL
        self.machineName = machineName
        self.collectors = collectors
        self.processes = processes
    }

    /// The tools this build reads (rows' `provider`), in order.
    public var providers: [String] { collectors.map(\.provider) }

    /// Replace a previous run's file before accepting a single request. Even
    /// the first poll has an explicit unknown for each configured reader.
    func prepare() -> Bool {
        if collectors.isEmpty {
            writeOnce()
            return !FileManager.default.fileExists(atPath: stateURL.path)
        }
        return publish(Array(repeating: .reading, count: collectors.count)) != nil
    }

    @discardableResult
    func publish(_ observations: [CollectorState.Observation]) -> CollectorState? {
        publish(CollectorState(machineName: machineName, now: Date(),
                               providers: providers, observations: observations))
    }

    /// One pass. Returns the document written, or nil when none was (also
    /// after `close()`: a pass still collecting then publishes nothing).
    @discardableResult
    public func writeOnce(now: Date = Date()) -> CollectorState? {
        guard !collectors.isEmpty else {
            publishLock.lock(); defer { publishLock.unlock() }
            guard !closed else { return nil }
            removeStateFile()
            record(state: nil, wrote: nil, problem: "This build has no session readers yet, so state.json is not written.")
            return nil
        }
        // The slow part (the readers) runs outside the publish lock, so
        // `close()` never waits for a reader that is stuck.
        return publish(CollectorState.collect(machineName: machineName, now: now,
                                              collectors: collectors, processes: processes))
    }

    private func publish(_ state: CollectorState) -> CollectorState? {
        publishLock.lock(); defer { publishLock.unlock() }
        guard !closed else { return nil }
        do {
            try SecureAtomicFileWriter.write(try state.encoded(), to: stateURL)
            record(state: state, wrote: state.generatedAt, problem: nil)
            return state
        } catch {
            // The earlier document (if any) stays as it was: a rename that
            // did not happen leaves the old file whole.
            record(state: nil, wrote: nil, problem: "state.json could not be written.")
            return nil
        }
    }

    /// The last document written and when, and why the last pass wrote none.
    public var status: (state: CollectorState?, writtenAt: Date?, problem: String?) {
        lock.lock(); defer { lock.unlock() }
        return (last, lastWrite, lastProblem)
    }

    /// A failed write keeps the last document (it is still the file on
    /// disk); with no collectors there is no document at all.
    private func record(state: CollectorState?, wrote: Date?, problem: String?) {
        lock.lock(); defer { lock.unlock() }
        if let state, let wrote {
            last = state
            lastWrite = wrote
        } else if collectors.isEmpty {
            last = nil
            lastWrite = nil
        }
        lastProblem = problem
    }

    /// Ends publication for good: waits for a write already under way, and
    /// every pass after this returns without writing or removing anything.
    /// The daemon calls it before it gives up its data folder.
    public func close() {
        publishLock.lock(); defer { publishLock.unlock() }
        closed = true
    }

    /// Removes a `state.json` left by an earlier run. A daemon with readers
    /// replaces it atomically in `prepare()` instead.
    public func discardPrevious() {
        publishLock.lock(); defer { publishLock.unlock() }
        guard !closed else { return }
        removeStateFile()
    }

    private func removeStateFile() {
        guard let directory = try? SecureDirectory(stateURL.deletingLastPathComponent()),
              (try? directory.regular(stateURL.lastPathComponent)) == true else { return }
        try? directory.remove(stateURL.lastPathComponent)
    }
}
