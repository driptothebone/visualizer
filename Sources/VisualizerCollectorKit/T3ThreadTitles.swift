import ClaudeVisualizerCore
import Foundation

struct T3NamedCollector: SessionCollector {
    let base: any SessionCollector
    let titles: T3ThreadTitles

    var provider: String { base.provider }

    func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        try collect(processes: processes, now: now, isCancelled: { false })
    }

    func collect(processes: ProcessTable, now: Date, isCancelled: () -> Bool) throws -> CollectorReading {
        let value = try base.collect(processes: processes, now: now, isCancelled: isCancelled)
        guard !isCancelled() else { throw CancellationError() }
        return naming(value)
    }

    /// Everything else T3 may know a row's thread by: the session's other
    /// native ids (#206), then the rollouts the Codex reader grouped under a
    /// root (`codex-session` children, #140).
    private static func otherIDs(_ session: CollectorSession) -> [String] {
        session.alsoKnownAs + session.children.filter { $0.role == "codex-session" }.map(\.id)
    }

    /// The ids of each run the row stands for: its own, and every live
    /// session folded into it.
    private static func runs(_ session: CollectorSession) -> [[String]] {
        [[session.id] + session.alsoKnownAs] + session.children
            .filter { ($0.role == "codex-session" || $0.role == "process") && $0.status != "dead" }
            .map { [$0.id] }
    }

    private func naming(_ reading: CollectorReading) -> CollectorReading {
        let keys = Set(reading.sessions.flatMap { session -> [T3ThreadTitles.SessionKey] in
            guard session.role == "session" else { return [] }
            return (Self.otherIDs(session) + Self.runs(session).joined()).compactMap {
                T3ThreadTitles.SessionKey(provider: session.provider, sessionID: $0)
            }
        })
        let snapshot = keys.isEmpty ? nil : titles.snapshot(for: keys)
        var output = reading
        // #206: a thread the user settled leaves the live list once idle.
        output.sessions.removeAll { session in
            session.role == "session"
                && ExternalStateRules.settledRowLeavesLiveList(status: session.status, operationalState: session.operationalState)
                && snapshot?.isSettled(provider: session.provider, runs: Self.runs(session)) == true
        }
        for index in output.sessions.indices {
            let session = output.sessions[index]
            guard session.role == "session" else { continue }
            if let title = snapshot?.title(provider: session.provider, sessionID: session.id,
                                           groupedSessionIDs: Self.otherIDs(session))
                .flatMap(T3DashboardTitles.shareable) {
                output.sessions[index].displayName = title
                output.sessions[index].displayNameSource = "t3"
            } else if (session.provider == "opencode" && session.displayNameSource == "t3")
                || snapshot?.hidesProviderTitle(provider: session.provider, sessionID: session.id) == true {
                output.sessions[index].displayName = "Session"
                output.sessions[index].hidesProviderTitle = true
                output.sessions[index].displayNameSource = nil
            }
        }
        return output
    }
}
