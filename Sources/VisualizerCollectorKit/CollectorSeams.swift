import Foundation

/// One process as the collector sees it. On Linux it is read from `/proc`
/// (P2); a field that could not be read is nil. Deliberately no command line:
/// arguments can carry secrets, and liveness never needs them.
public struct CollectorProcess: Equatable, Sendable {
    public let pid: Int32
    public let parentPID: Int32?
    /// When the process started (for telling a live pid from a reused one).
    public let startedAt: Date?
    /// The resolved executable (`/proc/<pid>/exe`).
    public let executablePath: String?
    /// The working directory (`/proc/<pid>/cwd`).
    public let workingDirectory: String?

    public init(pid: Int32, parentPID: Int32? = nil, startedAt: Date? = nil,
                executablePath: String? = nil, workingDirectory: String? = nil) {
        self.pid = pid
        self.parentPID = parentPID
        self.startedAt = startedAt
        self.executablePath = executablePath
        self.workingDirectory = workingDirectory
    }
}

/// The process table, read-only. Replaces the Mac's `pgrep`/`lsof`/`ps`/
/// `proc_pidinfo` probes: P2 implements it over `/proc`, tests use
/// `FixedProcessTable`.
public protocol ProcessTable: Sendable {
    /// Every process this user can see.
    func processes() -> [CollectorProcess]
    /// One process, or nil when it is gone (or not readable).
    func process(pid: Int32) -> CollectorProcess?
    /// The paths a process has open, or nil when they cannot be read. An
    /// empty array means "read, none open", never "unknown".
    func openFilePaths(pid: Int32) -> [String]?
}

/// A process table fixed in memory, for tests and fixture runs.
public struct FixedProcessTable: ProcessTable {
    public let rows: [CollectorProcess]
    public let openFiles: [Int32: [String]]

    public init(_ rows: [CollectorProcess], openFiles: [Int32: [String]] = [:]) {
        self.rows = rows
        self.openFiles = openFiles
    }

    public func processes() -> [CollectorProcess] { rows }
    public func process(pid: Int32) -> CollectorProcess? { rows.first { $0.pid == pid } }
    public func openFilePaths(pid: Int32) -> [String]? {
        guard process(pid: pid) != nil else { return nil }
        return openFiles[pid] ?? []
    }
}

/// What one tool's collector read in one pass.
public struct CollectorReading: Equatable, Sendable {
    public var sessions: [CollectorSession]
    /// The tool's subscription limits, only when its own files carry them.
    public var rateLimits: CollectorRateLimits?

    public init(sessions: [CollectorSession], rateLimits: CollectorRateLimits? = nil) {
        self.sessions = sessions
        self.rateLimits = rateLimits
    }
}

/// One tool's reader (P3: Claude Code, Codex; P4: Hermes, OpenCode).
///
/// Read-only by contract: a collector never writes, locks, provisions hooks
/// or status lines in, or otherwise changes a tool's files or databases, and
/// never reads credentials.
public protocol SessionCollector: Sendable {
    /// The tool, as the rows' `provider`: `claude`, `codex`, `hermes`, `opencode`.
    var provider: String { get }
    func collect(processes: ProcessTable, now: Date) throws -> CollectorReading
    func collect(processes: ProcessTable, now: Date, isCancelled: () -> Bool) throws -> CollectorReading
}

extension SessionCollector {
    /// Small readers need only check before starting. Transcript readers
    /// check again at file and chunk boundaries.
    public func collect(processes: ProcessTable, now: Date, isCancelled: () -> Bool) throws -> CollectorReading {
        guard !isCancelled() else { throw CancellationError() }
        return try collect(processes: processes, now: now)
    }
}

extension CollectorState {
    /// One document from every collector's reading. A collector that throws
    /// contributes no rows (they are unknown this pass, not empty) and is
    /// named in `unreadProviders`, which also withholds the machine-wide
    /// counts: an all-failed or partial pass never publishes a total of 0 (or
    /// a low total) as if it were known.
    public static func collect(machineName: String?, now: Date, collectors: [SessionCollector],
                               processes: ProcessTable) -> CollectorState {
        let observations = collectors.map { collector -> Observation in
            guard let value = try? collector.collect(processes: processes, now: now) else { return .failed }
            return .read(value)
        }
        return CollectorState(machineName: machineName, now: now, providers: collectors.map(\.provider),
                              observations: observations)
    }

    enum Observation: Sendable {
        case reading
        case failed
        case read(CollectorReading)
    }

    /// Publish in configured order, regardless of which reader finished first.
    init(machineName: String?, now: Date, providers: [String], observations: [Observation]) {
        precondition(providers.count == observations.count)
        var sessions: [CollectorSession] = []
        var limits: [String: CollectorRateLimits] = [:]
        var unread: [String] = []
        var reading: [String] = []
        for (provider, observation) in zip(providers, observations) {
            switch observation {
            case .reading: reading.append(provider)
            case .failed: unread.append(provider)
            case .read(let value):
                sessions += value.sessions
                if let rateLimits = value.rateLimits { limits[provider] = rateLimits }
            }
        }
        self.init(machineName: machineName, generatedAt: now, sessions: sessions,
                  rateLimits: limits, unreadProviders: unread, readingProviders: reading)
    }
}
