import ClaudeVisualizerCore
import Foundation

struct T3NamedCollector: SessionCollector {
    let base: any SessionCollector
    let titles: T3ThreadTitles

    var provider: String { base.provider }

    func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        naming(try base.collect(processes: processes, now: now))
    }

    /// Rollouts the Codex reader grouped under a root (`codex-session`
    /// children). T3 may know the thread only by one of them (#140).
    private static func groupedRunIDs(_ session: CollectorSession) -> [String] {
        session.children.filter { $0.role == "codex-session" }.map(\.id)
    }

    private func naming(_ reading: CollectorReading) -> CollectorReading {
        let keys = Set(reading.sessions.flatMap { session -> [T3ThreadTitles.SessionKey] in
            guard session.role == "session" else { return [] }
            return ([session.id] + Self.groupedRunIDs(session)).compactMap {
                T3ThreadTitles.SessionKey(provider: session.provider, sessionID: $0)
            }
        })
        let snapshot = keys.isEmpty ? nil : titles.snapshot(for: keys)
        var output = reading
        for index in output.sessions.indices {
            let session = output.sessions[index]
            guard session.role == "session" else { continue }
            if let title = snapshot?.title(provider: session.provider, sessionID: session.id,
                                           groupedSessionIDs: Self.groupedRunIDs(session)),
               T3DashboardTitles.allowsTitle(title) {
                output.sessions[index].displayName = title
                output.sessions[index].displayNameSource = "t3"
            } else if (session.provider == "opencode" && session.displayNameSource == "t3")
                || snapshot?.hidesProviderTitle(provider: session.provider, sessionID: session.id) == true {
                output.sessions[index].displayName = "Session"
                output.sessions[index].displayNameSource = nil
            }
        }
        return output
    }
}
