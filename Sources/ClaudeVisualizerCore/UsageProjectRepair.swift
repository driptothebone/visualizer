import Foundation
import SQLite3

/// #168: moves Claude Code and Codex day facts recorded under a folder's base
/// name to the repository that folder belongs to, where that can be shown.
///
/// Until #168, a Linux machine never walked a working directory under `/home`
/// (`UsageProjectResolver.automountRoots` applied there too), so every fact
/// fell back to its bucket label: the working directory's base name. For a Git
/// worktree that is the worktree folder, not the repository.
///
/// The only evidence used is the session's own transcript: the working
/// directories it recorded (Claude Code's top-level `cwd`, Codex's
/// `session_meta`/`turn_context` `cwd`). A row moves only when every recorded
/// directory with the row's base name resolves on disk, all to the same
/// repository. A transcript that is gone, a folder that is gone, a folder that
/// is not in a repository, or two repositories behind one base name leave the
/// row as it is. Nothing is inferred from folder layout or names.
///
/// Bounded and resumable: each round reads at most `byteBudget` bytes of
/// transcripts (at least one session, each file capped at
/// `maximumFileBytes`), and records how far it got in `progressKey`. When no
/// session is left it records `doneValue` and never runs again. Counts, money,
/// revisions and cursors are untouched: only `project_id` changes.
public enum CLILedgerProjectRepair {
    static let progressKey = "cli_project_repair.v1"
    static let doneValue = "done"
    public static let defaultByteBudget: Int64 = 64 * 1024 * 1024
    static let maximumFileBytes: Int64 = 256 * 1024 * 1024
    static let maximumDirectoriesPerSession = 512
    static let sessionsPerBatch = 256

    public struct Outcome: Equatable, Sendable {
        public var sessionsChecked = 0
        public var rowsMoved = 0
        public var bytesRead: Int64 = 0
        public var finished = false
    }

    struct Candidate: Equatable {
        let harness: String
        let sessionID: String
        var labels: Set<String>
    }

    public static func run(
        store: UsageLedgerStore,
        files: [CLILedgerSourceFile],
        installationID: String,
        byteBudget: Int64 = defaultByteBudget,
        resolver: UsageProjectResolver = .shared,
        isCancelled: () -> Bool = { false }
    ) throws -> Outcome {
        var outcome = Outcome()
        let progress = try store.metadataValue(forKey: progressKey)
        if progress == doneValue { outcome.finished = true; return outcome }
        var after: (String, String)?
        if let progress, let bar = progress.firstIndex(of: "|") {
            after = (String(progress[..<bar]), String(progress[progress.index(after: bar)...]))
        }
        var bySession: [String: [CLILedgerSourceFile]] = [:]
        for file in files { bySession[file.lane.harness.rawValue + "|" + file.sessionID, default: []].append(file) }

        var moves: [(Candidate, String, String)] = []
        var reached: (String, String)?
        var budget = byteBudget
        var exhausted = false
        batches: while true {
            let batch = try store.projectRepairCandidates(installationID: installationID, after: after,
                                                          limit: sessionsPerBatch)
            if batch.isEmpty { exhausted = true; break }
            for candidate in batch {
                if isCancelled() || (budget <= 0 && outcome.sessionsChecked > 0) { break batches }
                let labels = candidate.labels.filter { $0 != "tmp" && resolver.knownProject($0) == nil }
                let sessionFiles = labels.isEmpty ? [] : bySession[candidate.harness + "|" + candidate.sessionID] ?? []
                var directories: Set<String> = []
                for file in sessionFiles {
                    let read = workingDirectories(in: file)
                    budget -= read.bytes
                    outcome.bytesRead += read.bytes
                    directories.formUnion(read.directories)
                }
                for label in labels {
                    if let name = repository(for: label, directories: directories, resolver: resolver), name != label {
                        moves.append((candidate, label, name))
                    }
                }
                outcome.sessionsChecked += 1
                reached = (candidate.harness, candidate.sessionID)
            }
            after = reached
        }
        // Polled only when there was work: callers count these calls.
        if outcome.sessionsChecked > 0, isCancelled() { return outcome }
        try store.inTransaction {
            for (candidate, label, name) in moves {
                outcome.rowsMoved += try store.moveProject(installationID: installationID, harness: candidate.harness,
                                                           sessionID: candidate.sessionID, from: label, to: name)
            }
            if !moves.isEmpty { try store.reconcileProjectNames() }
            let value = exhausted ? doneValue : reached.map { $0.0 + "|" + $0.1 }
            if let value { try store.writeMetadata(key: progressKey, value: value) }
        }
        outcome.finished = exhausted
        return outcome
    }

    /// The one repository every recorded directory named `label` resolves to,
    /// or nil (none recorded, one unresolved, or more than one repository).
    static func repository(for label: String, directories: Set<String>, resolver: UsageProjectResolver) -> String? {
        let matching = directories.filter { PathFormatting.projectLabel(fromWorkingDirectory: $0) == label }
        guard !matching.isEmpty else { return nil }
        var names: Set<String> = []
        for directory in matching {
            guard let name = resolver.projectID(forWorkingDirectory: directory) else { return nil }
            names.insert(name)
        }
        return names.count == 1 ? names.first : nil
    }

    static let marker = Data("\"cwd\"".utf8)

    /// The working directories a transcript recorded, read line by line in
    /// bounded chunks. Only the fields the importer itself reads count.
    static func workingDirectories(in file: CLILedgerSourceFile) -> (directories: Set<String>, bytes: Int64) {
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return ([], 0) }
        defer { try? handle.close() }
        var directories: Set<String> = []
        var pending = Data()
        var bytes: Int64 = 0
        func take(_ line: Data) {
            guard line.range(of: marker) != nil,
                  let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
            let cwd: String?
            switch file.lane {
            case .claudeCode:
                cwd = json["cwd"] as? String
            case .codexCLI:
                let type = json["type"] as? String
                cwd = type == "session_meta" || type == "turn_context"
                    ? (json["payload"] as? [String: Any])?["cwd"] as? String : nil
            }
            if let cwd, directories.count < maximumDirectoriesPerSession { directories.insert(cwd) }
        }
        JSONLChunkReader.forEachChunk(handle) { chunk in
            bytes += Int64(chunk.count)
            pending.append(chunk)
            if let end = pending.lastIndex(of: 0x0A) {
                for line in pending[pending.startIndex..<end].split(separator: 0x0A, omittingEmptySubsequences: true) {
                    take(Data(line))
                }
                pending = Data(pending[pending.index(after: end)...])
            }
            return bytes < maximumFileBytes
        }
        if !pending.isEmpty, bytes < maximumFileBytes { take(pending) }
        return (directories, bytes)
    }
}

extension UsageLedgerStore {
    /// This machine's Claude Code and Codex sessions holding a day fact with a
    /// project, after `after` in (harness, session) order, with the projects
    /// they hold. Imported facts (`peer-`) are never candidates.
    func projectRepairCandidates(installationID: String, after: (String, String)?, limit: Int) throws
        -> [CLILedgerProjectRepair.Candidate] {
        let sql = "SELECT harness, child_session_id, project_id FROM usage_fact "
            + "WHERE installation_id = ?1 AND harness IN ('claudeCode','codexCLI') AND period_grain = 'day' "
            + "AND source_event_id NOT LIKE 'peer-%' AND project_id IS NOT NULL AND child_session_id IS NOT NULL "
            + "AND (harness, child_session_id) IN (SELECT DISTINCT harness, child_session_id FROM usage_fact "
            + "WHERE installation_id = ?1 AND harness IN ('claudeCode','codexCLI') AND period_grain = 'day' "
            + "AND source_event_id NOT LIKE 'peer-%' AND project_id IS NOT NULL AND child_session_id IS NOT NULL "
            + "AND (harness, child_session_id) > (?2, ?3) ORDER BY harness, child_session_id LIMIT ?4) "
            + "ORDER BY harness, child_session_id;"
        return try withStatement(sql) { statement in
            try bind(statement, 1, installationID)
            try bind(statement, 2, after?.0 ?? "")
            try bind(statement, 3, after?.1 ?? "")
            try bindInt64(statement, 4, Int64(limit))
            var result: [CLILedgerProjectRepair.Candidate] = []
            while try stepRow(statement) {
                guard let harness = columnText(statement, 0), let session = columnText(statement, 1),
                      let project = columnText(statement, 2) else { continue }
                if let last = result.last, last.harness == harness, last.sessionID == session {
                    result[result.count - 1].labels.insert(project)
                } else {
                    result.append(.init(harness: harness, sessionID: session, labels: [project]))
                }
            }
            return result
        }
    }

    /// Moves one session's day facts from `label` to `name`. Attribution only.
    func moveProject(installationID: String, harness: String, sessionID: String, from label: String, to name: String) throws -> Int {
        try withStatement("UPDATE usage_fact SET project_id = ? WHERE installation_id = ? AND harness = ? "
            + "AND child_session_id = ? AND project_id = ? AND period_grain = 'day' AND source_event_id NOT LIKE 'peer-%';") { statement in
            try bind(statement, 1, name)
            try bind(statement, 2, installationID)
            try bind(statement, 3, harness)
            try bind(statement, 4, sessionID)
            try bind(statement, 5, label)
            try stepToCompletion(statement)
            return Int(sqlite3_changes(sqlite3_db_handle(statement)))
        }
    }
}

/// #168, Hermes: facts recorded with no project while their session's working
/// directory could not be walked (every path under `/home` on Linux) take the
/// project the importer gives that session today: the repository its recorded
/// `cwd` resolves to, else its recorded `git_repo_root`
/// (`HermesLedgerIngestion`'s own rule). Only facts with no project are
/// touched; a session whose folder is gone, is not in a repository or recorded
/// no folder stays without one. Once per profile database
/// (`progressPrefix` + a digest of the profile), never re-run.
public enum HermesProjectRepair {
    static let progressPrefix = "hermes_project_repair.v1."
    static let maximumSessions = 200_000

    public struct Outcome: Equatable, Sendable {
        public var profilesRepaired = 0
        public var rowsMoved = 0
    }

    static func progressKey(profileID: String) -> String {
        progressPrefix + String(CLILedgerText.sha256Hex(profileID).prefix(16))
    }

    public static func run(
        store: UsageLedgerStore,
        profiles: [(profileID: String, databasePath: String)],
        installationID: String,
        resolver: UsageProjectResolver = .shared,
        isCancelled: () -> Bool = { false }
    ) throws -> Outcome {
        var outcome = Outcome()
        for profile in profiles {
            if isCancelled() { break }
            let key = progressKey(profileID: profile.profileID)
            guard try store.metadataValue(forKey: key) == nil,
                  let sessions = sessionDirectories(databasePath: profile.databasePath) else { continue }
            var projects: [String: String] = [:]
            for session in sessions {
                if let project = resolver.hermesProjectID(forWorkingDirectory: session.cwd)
                    ?? resolver.projectID(forRecordedRepositoryRoot: session.repositoryRoot) {
                    projects[session.id] = project
                }
            }
            try store.inTransaction {
                for (session, project) in projects.sorted(by: { $0.key < $1.key }) {
                    outcome.rowsMoved += try store.fillHermesProject(installationID: installationID, profileID: profile.profileID,
                                                                     sessionID: session, project: project)
                }
                if !projects.isEmpty { try store.reconcileProjectNames() }
                try store.writeMetadata(key: key, value: "done")
            }
            outcome.profilesRepaired += 1
        }
        return outcome
    }

    /// Every session's recorded `cwd` and `git_repo_root` (when the column
    /// exists), or nil when the database cannot be read.
    static func sessionDirectories(databasePath: String) -> [(id: String, cwd: String?, repositoryRoot: String?)]? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(db) }
        guard let columns = HermesLedgerSourceReader.tableColumns(db, table: "sessions"),
              columns.contains("id"), columns.contains("cwd") else { return nil }
        let root = columns.contains("git_repo_root") ? "git_repo_root" : "NULL"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, cwd, \(root) FROM sessions LIMIT \(maximumSessions);", -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        var rows: [(id: String, cwd: String?, repositoryRoot: String?)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = HermesLedgerSourceReader.text(statement, 0) else { continue }
            rows.append((id, HermesLedgerSourceReader.text(statement, 1), HermesLedgerSourceReader.text(statement, 2)))
        }
        return rows
    }
}

extension UsageLedgerStore {
    /// Gives one Hermes session's facts with no project `project`.
    func fillHermesProject(installationID: String, profileID: String, sessionID: String, project: String) throws -> Int {
        try withStatement("UPDATE usage_fact SET project_id = ? WHERE installation_id = ? AND harness = 'hermes' "
            + "AND profile_id = ? AND coalesce(child_session_id, parent_session_id) = ? AND project_id IS NULL "
            + "AND source_event_id NOT LIKE 'peer-%';") { statement in
            try bind(statement, 1, project)
            try bind(statement, 2, installationID)
            try bind(statement, 3, profileID)
            try bind(statement, 4, sessionID)
            try stepToCompletion(statement)
            return Int(sqlite3_changes(sqlite3_db_handle(statement)))
        }
    }
}
