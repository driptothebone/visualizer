import Foundation

/// Hermes background commands as Blob World robots.
///
/// Stock Hermes keeps its live background processes in each profile's
/// `processes.json` (its crash-recovery checkpoint): one entry per running
/// `terminal(background=true)` command with its process id, kernel start time
/// and the Hermes session that owns it. Finished processes are removed from the
/// file. Only the program label is exported, never the command line, which can
/// carry a secret (same rule as Claude robots).
public enum HermesBackgroundProcessRules {
    /// Most entries read from one file; a corrupt file cannot flood the scene.
    public static let maxEntriesPerFile = 256

    public struct Entry: Equatable, Sendable {
        /// Hermes' own process id, e.g. `proc_7adfd5d8f1fa`.
        public let id: String
        public let label: String
        public let pid: Int
        /// `round(create_time * 100)` as Hermes records it, when present.
        public let hostStartCentiseconds: Int64?
        public let startedAt: Date?
        /// Hermes session ids that own this process (owner task and parent).
        public let ownerSessionIDs: Set<String>

        public init(id: String, label: String, pid: Int, hostStartCentiseconds: Int64?,
                    startedAt: Date?, ownerSessionIDs: Set<String>) {
            self.id = id
            self.label = label
            self.pid = pid
            self.hostStartCentiseconds = hostStartCentiseconds
            self.startedAt = startedAt
            self.ownerSessionIDs = ownerSessionIDs
        }
    }

    /// Decodes one `processes.json`. Nil for an unreadable file; malformed
    /// entries are skipped individually. Only host-scoped processes count:
    /// a container or WSL pid does not name a process on this Mac.
    public static func decode(_ data: Data) -> [Entry]? {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
        var entries: [Entry] = []
        for case let raw as [String: Any] in array.prefix(maxEntriesPerFile) {
            guard let id = raw["session_id"] as? String, id.hasPrefix("proc_"), id.count <= 64,
                  let pid = (raw["pid"] as? NSNumber)?.intValue, pid > 1, pid <= Int(Int32.max) else { continue }
            if let scope = raw["pid_scope"] as? String, !scope.isEmpty, scope != "host" { continue }
            if raw["wsl_chain"] as? Bool == true { continue }
            var owners: Set<String> = []
            for key in ["owner_task_id", "parent_session_id"] {
                if let value = raw[key] as? String, !value.isEmpty, value.count <= 128 { owners.insert(value) }
            }
            guard !owners.isEmpty else { continue }
            let command = raw["command"] as? String
            let started = (raw["started_at"] as? NSNumber)?.doubleValue
            entries.append(Entry(
                id: id,
                label: command.flatMap(BackgroundProcessRules.programLabel(fromCommand:)) ?? "shell",
                pid: pid,
                hostStartCentiseconds: (raw["host_start_time"] as? NSNumber)?.int64Value,
                startedAt: started.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                ownerSessionIDs: owners
            ))
        }
        return entries
    }

    /// Several profile files can list the same process (the shared gateway
    /// hands entries between them); one robot per Hermes process id.
    public static func merged(_ files: [[Entry]]) -> [Entry] {
        var seen: Set<String> = []
        var result: [Entry] = []
        for entry in files.joined() where seen.insert(entry.id).inserted { result.append(entry) }
        return result
    }

    /// True when the live process still is the one Hermes started. Kernel pids
    /// are recycled, so a recorded start time must match within 0.05 s; an
    /// entry without one is accepted only while the pid is alive.
    public static func isSameProcess(entry: Entry, liveStartCentiseconds: Int64?) -> Bool {
        guard let live = liveStartCentiseconds else { return false }
        guard let recorded = entry.hostStartCentiseconds else { return true }
        return abs(recorded - live) <= 5
    }

    /// The robots for one conversation: live entries owned by any of its
    /// session ids (segments and delegated children).
    public static func tasks(for sessionIDs: Set<String>, entries: [Entry]) -> [BackgroundTaskInfo] {
        entries
            .filter { !$0.ownerSessionIDs.isDisjoint(with: sessionIDs) }
            .sorted { ($0.startedAt ?? .distantPast, $0.id) < ($1.startedAt ?? .distantPast, $1.id) }
            .map {
                BackgroundTaskInfo(id: $0.id, kind: "shell", label: $0.label, description: nil,
                                   startedAt: $0.startedAt, processState: .running, pid: $0.pid)
            }
    }
}
