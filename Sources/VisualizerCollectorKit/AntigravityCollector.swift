import ClaudeVisualizerCore
import Foundation

/// Antigravity (`agy`) sessions that T3 Code runs, issue #11: their lifecycle
/// from T3's own `statev2.sqlite` through `T3AntigravityLifecycle` (read-only,
/// index-backed, never a sidecar), into rows of the P1 `CollectorState`
/// contract. The tool is `antigravity`; T3 is where it ran, not a provider.
///
/// - Only threads of T3 instances whose driver is `antigravity` are read
///   (`T3AntigravityInstances`: the driver field of T3's settings, plus the
///   default instance), and only those with activity inside the roster
///   window.
/// - `status` follows T3's own thread, run and session state: a running run
///   is `working`; anything else T3 still holds (waiting on a request,
///   finished, failed, idle) is `available`. When the process table was read
///   and no `agy` process runs, nothing can be working, so a `working`
///   reading is published as `unknown`.
/// - A session T3 released normally (`stopped`) is Ended: status `dead`
///   (never live, never counted, on any build) with lifecycle `ended`, which
///   `CollectorState` still publishes and the Mac lists as Ended
///   (`SessionLifecycle.reportsEnded`).
/// - A working row's timer (`currentTaskStartedAt`) is the run's own start
///   as T3 records it (issue #23), never the time it was queued; none while
///   T3 has not recorded a start.
/// - `lifecycle` carries T3's state itself (`SessionLifecycle`), so the Mac
///   tells an approval prompt from a completed or failed run.
/// - The row's name is T3's thread title, when it passes the dashboard's
///   title rule; else none.
/// - `model` is the model T3 recorded for the latest run (else the session's).
///   The backend, the context window, tokens and money are left unknown:
///   statev2 is never a usage source, and this reader adds none.
/// - Settings or a database that cannot be read safely now throw, so the
///   pass names the tool as unread instead of publishing an empty list.
public struct AntigravityCollector: SessionCollector {
    public let provider = SessionProvider.antigravity.rawValue
    public let databaseURL: URL
    public let settingsURL: URL

    public init(databaseURL: URL, settingsURL: URL) {
        self.databaseURL = databaseURL
        self.settingsURL = settingsURL
    }

    /// T3's files, where `T3ThreadTitles` reads them.
    public static func standard(home: URL) -> AntigravityCollector {
        let state = T3AntigravityInstances.stateDirectory(home: home)
        return AntigravityCollector(databaseURL: state.appendingPathComponent("statev2.sqlite"),
                                    settingsURL: state.appendingPathComponent("settings.json"))
    }

    public enum ReadError: Error, Equatable {
        /// T3's settings exist but are not what T3 writes.
        case settingsUnreadable
        /// T3's database exists but could not be read safely right now.
        case databaseUnreadable
    }

    /// Threads whose latest activity is older than this are not published.
    public static let rosterRecencyWindow: TimeInterval = DomainTiming.OpenCode.rosterRecencyWindow

    /// Executable names that are an Antigravity agent process.
    static let processNames: Set<String> = ["agy", "antigravity"]

    public func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        guard let instances = T3AntigravityInstances.ids(settingsURL: settingsURL) else {
            throw ReadError.settingsUnreadable
        }
        guard !instances.isEmpty else { return CollectorReading(sessions: []) }
        guard let threads = T3AntigravityLifecycle.threads(databaseURL: databaseURL, instanceIDs: instances) else {
            throw ReadError.databaseUnreadable
        }
        let table = processes.processes()
        // The collector itself is always in the table: empty means unread.
        let authoritative = !table.isEmpty
        let agentRunning = table.contains { process in
            guard let path = process.executablePath else { return false }
            return Self.processNames.contains(URL(fileURLWithPath: path).lastPathComponent)
        }
        let sessions = threads.values.compactMap { thread -> CollectorSession? in
            // The working timer counts from when the run reached the provider,
            // never from when it was requested: a follow-up T3 queued behind
            // another run keeps its queue time as `requested_at`. No start
            // recorded yet is no timer.
            let started = Self.date(thread.startedAt)
            // T3 releases a session without touching the thread row, so an
            // ended thread's last moment is its session's own change.
            let released = thread.state == .ended ? Self.date(thread.sessionUpdatedAt) : nil
            let lastActive = [Self.date(thread.completedAt), Self.date(thread.updatedAt), Self.date(thread.requestedAt),
                              started, released]
                .compactMap { $0 }.max()
            guard let lastActive, abs(now.timeIntervalSince(lastActive)) <= Self.rosterRecencyWindow else { return nil }
            let status = Self.status(thread.state, agentRunning: agentRunning, processTableRead: authoritative)
            var session = CollectorSession(
                id: thread.nativeID,
                provider: provider,
                displayName: thread.title,
                role: "session",
                status: status,
                operationalState: ExternalStateRules.operationalState(rosterStatus: status, activeChildAgentCount: 0),
                model: thread.model.flatMap { $0.isEmpty ? nil : $0 },
                timestamps: CollectorTimestamps(
                    lastActiveAt: lastActive,
                    currentTaskStartedAt: thread.state == .working ? started : nil,
                    endedAt: thread.state == .ended ? lastActive : nil,
                    sourceObservedAt: now
                ),
                children: []
            )
            // The title is T3's own thread title, named as such.
            if session.displayName != nil { session.displayNameSource = "t3" }
            // T3's own lifecycle rides beside the roster status: waiting on an
            // approval, completed, failed and idle are all `available`, and
            // only this tells them apart; `ended` marks a `dead` row as one T3
            // itself reported stopped, which the publication keeps.
            session.lifecycle = thread.state.rawValue
            return session
        }
        return CollectorReading(sessions: sessions.sorted { $0.id < $1.id })
    }

    static func status(_ state: T3AntigravityLifecycle.State, agentRunning: Bool, processTableRead: Bool) -> String {
        switch state {
        // Ended is never live: `dead` keeps it out of every count and live
        // consumer on every build; the `ended` lifecycle lets it be listed.
        case .ended: return "dead"
        case .working: return processTableRead && !agentRunning ? "unknown" : "working"
        case .waiting, .finished, .failed, .idle: return "available"
        }
    }

    /// T3 stores ISO 8601 instants, with or without fractional seconds.
    static func date(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
