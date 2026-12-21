import Foundation
import SQLite3

/// #168: moves Claude Code and Codex day facts recorded under a folder's base
/// name to the repository that folder belongs to, where that can be shown.
///
/// Until #168, a Linux machine never walked a working directory under `/home`,
/// so every fact fell back to its bucket label: the working directory's base
/// name. For a Git worktree that is the worktree folder, not the repository.
///
/// The only evidence is the session's own transcript: the working directories
/// it recorded (Claude Code's top-level `cwd`, Codex's `session_meta` /
/// `turn_context` `cwd`), resolved through Git as they are today. A row moves
/// only when the WHOLE transcript was read and every recorded directory with
/// the row's base name resolves to one repository. A transcript that is gone,
/// a folder that is gone or outside Git, two repositories behind one name, a
/// line too long to read in one round, or a row already named after a known
/// repository: the row stays as it is. Nothing is inferred from names.
///
/// Bounded per round: at most `maximumSessionsPerRound` sessions and
/// `byteBudget` transcript bytes (a hard limit: a session larger than that is
/// read across rounds, its read position and the repositories seen so far kept
/// in `progressKey`, never a path). One candidate query per round. Cancellable
/// between sessions and between reads; a cancelled round commits nothing.
/// When no session is left it records `done` and never runs again. Counts,
/// money, revisions and cursors are untouched: only `project_id` changes.
public enum CLILedgerProjectRepair {
    static let progressKey = "cli_project_repair.v1"
    public static let defaultByteBudget: Int64 = CLILedgerTiming.roundByteBudget
    public static let defaultMaximumSessionsPerRound = 256
    static let chunkBytes: Int64 = 4 * 1024 * 1024

    /// Why a (session, project) pair was left as it was.
    public enum Reason: String, Codable, CaseIterable, Sendable {
        case temporaryFolder, alreadyRepository, noTranscript, noMatchingFolder,
             folderGone, outsideGit, ambiguous, cutShort
    }

    public struct Totals: Codable, Equatable, Sendable {
        public var rowsMoved = 0
        public var rowsLeft: [String: Int] = [:]
        public var sessionsChecked = 0
        public var bytesRead: Int64 = 0
    }

    public struct Outcome: Equatable, Sendable {
        public var sessionsChecked = 0
        public var rowsMoved = 0
        public var bytesRead: Int64 = 0
        public var finished = false
        public var cancelled = false
    }

    struct Evidence: Codable, Equatable {
        var names: Set<String> = []
        var gone = false
        var outsideGit = false
    }

    /// The session being read across rounds.
    struct Scan: Codable, Equatable {
        var harness: String
        var sessionID: String
        var fileIndex = 0
        var fileCursor: String?
        var offset: Int64 = 0
        var evidence: [String: Evidence] = [:]
    }

    struct State: Codable, Equatable {
        var done = false
        var afterHarness: String?
        var afterSession: String?
        var scan: Scan?
        var totals = Totals()
    }

    struct Candidate: Equatable {
        let harness: String
        let sessionID: String
        var rows: [String: Int]
    }

    static func loadState(_ store: UsageLedgerStore) throws -> State {
        guard let value = try store.metadataValue(forKey: progressKey),
              let state = try? JSONDecoder().decode(State.self, from: Data(value.utf8)) else { return State() }
        return state
    }

    public static func run(
        store: UsageLedgerStore,
        files: [CLILedgerSourceFile],
        installationID: String,
        byteBudget: Int64 = defaultByteBudget,
        maximumSessions: Int = defaultMaximumSessionsPerRound,
        resolver: UsageProjectResolver = .shared,
        isCancelled: () -> Bool = { false }
    ) throws -> Outcome {
        var outcome = Outcome()
        var state = try loadState(store)
        if state.done { outcome.finished = true; return outcome }
        let after = state.afterHarness.flatMap { harness in state.afterSession.map { (harness, $0) } }
        let candidates = try store.projectRepairCandidates(installationID: installationID, after: after,
                                                           limit: max(1, maximumSessions))
        var bySession: [String: [CLILedgerSourceFile]] = [:]
        for file in files { bySession[file.lane.harness.rawValue + "|" + file.sessionID, default: []].append(file) }

        var moves: [(Candidate, String, String)] = []
        var roundTotals = Totals()
        var budget = max(0, byteBudget)
        var stoppedEarly = false
        sessions: for candidate in candidates {
            if isCancelled() { outcome.cancelled = true; return outcome }
            var scan = state.scan.flatMap { $0.harness == candidate.harness && $0.sessionID == candidate.sessionID ? $0 : nil }
                ?? Scan(harness: candidate.harness, sessionID: candidate.sessionID)
            var left: [Reason: Int] = [:]
            var labels: Set<String> = []
            for (label, rows) in candidate.rows {
                if label == "tmp" { left[.temporaryFolder, default: 0] += rows }
                else if resolver.knownProject(label) != nil { left[.alreadyRepository, default: 0] += rows }
                else { labels.insert(label) }
            }
            let sessionFiles = (bySession[candidate.harness + "|" + candidate.sessionID] ?? []).sorted { $0.cursorID < $1.cursorID }
            var cutShort = false
            if !labels.isEmpty, !sessionFiles.isEmpty {
                // A file list that changed since the scan began restarts it.
                if scan.fileIndex >= sessionFiles.count
                    || (scan.fileCursor != nil && scan.fileCursor != sessionFiles[scan.fileIndex].cursorID) {
                    scan = Scan(harness: candidate.harness, sessionID: candidate.sessionID)
                }
                while scan.fileIndex < sessionFiles.count {
                    let file = sessionFiles[scan.fileIndex]
                    scan.fileCursor = file.cursorID
                    let read = workingDirectories(in: file, from: scan.offset, budget: budget,
                                                  fullBudget: budget == byteBudget, isCancelled: isCancelled)
                    budget -= read.bytes
                    outcome.bytesRead += read.bytes
                    roundTotals.bytesRead += read.bytes
                    if read.cancelled { outcome.cancelled = true; return outcome }
                    for directory in read.directories {
                        guard let label = PathFormatting.projectLabel(fromWorkingDirectory: directory), labels.contains(label) else { continue }
                        if let name = resolver.projectID(forWorkingDirectory: directory) {
                            scan.evidence[label, default: Evidence()].names.insert(name)
                        } else if FileManager.default.fileExists(atPath: URL(fileURLWithPath: directory).standardizedFileURL.path) {
                            scan.evidence[label, default: Evidence()].outsideGit = true
                        } else {
                            scan.evidence[label, default: Evidence()].gone = true
                        }
                    }
                    if read.cutShort { cutShort = true; break }
                    if !read.reachedEnd {
                        scan.offset = read.offset
                        state.scan = scan
                        stoppedEarly = true
                        break sessions
                    }
                    scan.fileIndex += 1
                    scan.offset = 0
                }
            }
            // The whole session was read (or there was nothing to read).
            for label in labels {
                let rows = candidate.rows[label] ?? 0
                let evidence = scan.evidence[label] ?? Evidence()
                let reason: Reason?
                if sessionFiles.isEmpty { reason = .noTranscript }
                else if cutShort { reason = .cutShort }
                else if evidence.gone { reason = .folderGone }
                else if evidence.outsideGit { reason = .outsideGit }
                else if evidence.names.count > 1 { reason = .ambiguous }
                else if evidence.names.isEmpty { reason = .noMatchingFolder }
                else { reason = nil }
                if let reason { left[reason, default: 0] += rows }
                else if let name = evidence.names.first {
                    if name == label { left[.alreadyRepository, default: 0] += rows }
                    else { moves.append((candidate, label, name)) }
                }
            }
            for (reason, rows) in left { roundTotals.rowsLeft[reason.rawValue, default: 0] += rows }
            roundTotals.sessionsChecked += 1
            outcome.sessionsChecked += 1
            state.scan = nil
            state.afterHarness = candidate.harness
            state.afterSession = candidate.sessionID
            if budget <= 0 { stoppedEarly = true; break }
        }
        if !stoppedEarly, candidates.count < max(1, maximumSessions) { state.done = true }
        if isCancelled() { outcome.cancelled = true; return outcome }
        try store.inTransaction {
            for (candidate, label, name) in moves {
                roundTotals.rowsMoved += try store.moveProject(installationID: installationID, harness: candidate.harness,
                                                               sessionID: candidate.sessionID, from: label, to: name)
            }
            if !moves.isEmpty { try store.reconcileProjectNames() }
            state.totals.rowsMoved += roundTotals.rowsMoved
            state.totals.sessionsChecked += roundTotals.sessionsChecked
            state.totals.bytesRead += roundTotals.bytesRead
            for (reason, rows) in roundTotals.rowsLeft { state.totals.rowsLeft[reason, default: 0] += rows }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try store.writeMetadata(key: progressKey, value: String(decoding: try encoder.encode(state), as: UTF8.self))
        }
        outcome.rowsMoved = roundTotals.rowsMoved
        outcome.finished = state.done
        if roundTotals.sessionsChecked > 0 || state.done {
            NSLog("Usage project repair (Claude Code, Codex): %@", UsageProjectRepairLog.line(
                round: roundTotals.rowsMoved, left: roundTotals.rowsLeft, sessions: roundTotals.sessionsChecked,
                bytes: roundTotals.bytesRead, totals: state.done ? (state.totals.rowsMoved, state.totals.rowsLeft) : nil))
        }
        return outcome
    }

    static let marker = Data("\"cwd\"".utf8)

    struct Read {
        var directories: Set<String> = []
        var bytes: Int64 = 0
        /// The byte after the last whole line read.
        var offset: Int64
        var reachedEnd = false
        /// One line is longer than a whole round's budget: it can never be read.
        var cutShort = false
        var cancelled = false
    }

    /// The working directories recorded from `offset` on, reading at most
    /// `budget` bytes, in whole lines. Only the fields the importer reads count.
    static func workingDirectories(in file: CLILedgerSourceFile, from offset: Int64, budget: Int64,
                                   fullBudget: Bool, isCancelled: () -> Bool) -> Read {
        var read = Read(offset: offset)
        guard budget > 0 else { return read }
        guard let handle = FileHandle(forReadingAtPath: file.path) else { read.reachedEnd = true; return read }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: UInt64(max(0, offset))) } catch { read.reachedEnd = true; return read }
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
            if let cwd { read.directories.insert(cwd) }
        }
        var pending = Data()
        while read.bytes < budget {
            if isCancelled() { read.cancelled = true; return read }
            let size = Int(min(chunkBytes, budget - read.bytes))
            let chunk = handle.readData(ofLength: size)
            if chunk.isEmpty {
                if !pending.isEmpty { take(pending); read.offset += Int64(pending.count) }
                read.reachedEnd = true
                return read
            }
            read.bytes += Int64(chunk.count)
            pending.append(chunk)
            if let end = pending.lastIndex(of: 0x0A) {
                let whole = pending[pending.startIndex...end]
                for line in whole.split(separator: 0x0A, omittingEmptySubsequences: true) { take(Data(line)) }
                read.offset += Int64(whole.count)
                pending = Data(pending[pending.index(after: end)...])
            }
        }
        // Budget spent. A line that filled a whole round's budget never fits.
        if fullBudget, read.offset == offset { read.cutShort = true }
        return read
    }
}

/// One log line of counts. Never a name or a path.
enum UsageProjectRepairLog {
    static func line(round moved: Int, left: [String: Int], sessions: Int, bytes: Int64,
                     totals: (moved: Int, left: [String: Int])?) -> String {
        func describe(_ left: [String: Int]) -> String {
            left.isEmpty ? "none" : left.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        }
        var text = "this round \(moved) rows moved, left: \(describe(left)) (\(sessions) sessions, \(bytes) bytes read)"
        if let totals { text += "; finished: \(totals.moved) rows moved in all, left: \(describe(totals.left))" }
        return text
    }
}

extension UsageLedgerStore {
    /// This machine's Claude Code and Codex sessions holding a day fact with a
    /// project, after `after` in (harness, session) order, with their projects
    /// and row counts. Imported facts (another installation, or `peer-`) are
    /// never candidates.
    func projectRepairCandidates(installationID: String, after: (String, String)?, limit: Int) throws
        -> [CLILedgerProjectRepair.Candidate] {
        let local = "installation_id = ?1 AND harness IN ('claudeCode','codexCLI') AND period_grain = 'day' "
            + "AND source_event_id NOT LIKE 'peer-%' AND project_id IS NOT NULL AND child_session_id IS NOT NULL"
        let sql = "SELECT harness, child_session_id, project_id, count(*) FROM usage_fact WHERE \(local) "
            + "AND (harness, child_session_id) IN (SELECT DISTINCT harness, child_session_id FROM usage_fact WHERE \(local) "
            + "AND (harness, child_session_id) > (?2, ?3) ORDER BY harness, child_session_id LIMIT ?4) "
            + "GROUP BY harness, child_session_id, project_id ORDER BY harness, child_session_id;"
        return try withStatement(sql) { statement in
            try bind(statement, 1, installationID)
            try bind(statement, 2, after?.0 ?? "")
            try bind(statement, 3, after?.1 ?? "")
            try bindInt64(statement, 4, Int64(limit))
            var result: [CLILedgerProjectRepair.Candidate] = []
            while try stepRow(statement) {
                guard let harness = columnText(statement, 0), let session = columnText(statement, 1),
                      let project = columnText(statement, 2) else { continue }
                let rows = Int(columnInt64(statement, 3) ?? 0)
                if let last = result.last, last.harness == harness, last.sessionID == session {
                    result[result.count - 1].rows[project] = rows
                } else {
                    result.append(.init(harness: harness, sessionID: session, rows: [project: rows]))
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
/// project the importer would give that session today: the repository its
/// recorded `cwd` resolves to now, else its recorded `git_repo_root`
/// (`HermesLedgerIngestion`'s own rule). Only facts with no project are
/// touched; a session whose folder is gone, is outside Git, recorded no folder
/// or is gone from Hermes's database stays without one.
///
/// Bounded per round: at most `maximumRowsPerRound` rows across all profiles,
/// selected by row id from the facts with no project, each session looked up
/// once by its id, each row updated by its id. Progress per profile
/// (`progressPrefix` + a digest of the profile) resumes the next round; a
/// profile is `done` when no row with no project is left after its position.
/// Cancellable between profiles and between lookups; a cancelled profile
/// commits nothing.
public enum HermesProjectRepair {
    static let progressPrefix = "hermes_project_repair.v1."
    public static let defaultMaximumRowsPerRound = 2_000

    public enum Reason: String, CaseIterable, Sendable, Error {
        case sessionGone, noFolder, folderGone, outsideGit
    }

    public struct Outcome: Equatable, Sendable {
        public var profilesFinished = 0
        public var rowsChecked = 0
        public var rowsMoved = 0
        public var cancelled = false
    }

    struct State: Codable, Equatable {
        var done = false
        var afterFactID: Int64 = 0
        var rowsMoved = 0
        var rowsLeft: [String: Int] = [:]
    }

    static func progressKey(profileID: String) -> String {
        progressPrefix + String(CLILedgerText.sha256Hex(profileID).prefix(16))
    }

    static func loadState(_ store: UsageLedgerStore, profileID: String) throws -> State {
        guard let value = try store.metadataValue(forKey: progressKey(profileID: profileID)),
              let state = try? JSONDecoder().decode(State.self, from: Data(value.utf8)) else { return State() }
        return state
    }

    /// Whether any profile still has work: callers poll nothing otherwise.
    public static func hasWork(store: UsageLedgerStore, profileIDs: [String]) -> Bool {
        profileIDs.contains { (try? loadState(store, profileID: $0).done) != true }
    }

    public static func run(
        store: UsageLedgerStore,
        profiles: [(profileID: String, databasePath: String)],
        installationID: String,
        maximumRows: Int = defaultMaximumRowsPerRound,
        resolver: UsageProjectResolver = .shared,
        isCancelled: () -> Bool = { false }
    ) throws -> Outcome {
        var outcome = Outcome()
        var remaining = max(1, maximumRows)
        for profile in profiles where remaining > 0 {
            var state = try loadState(store, profileID: profile.profileID)
            guard !state.done else { continue }
            if isCancelled() { outcome.cancelled = true; break }
            let rows = try store.hermesRowsWithoutProject(installationID: installationID, profileID: profile.profileID,
                                                          after: state.afterFactID, limit: remaining)
            var moves: [(Int64, String)] = []
            var left: [Reason: Int] = [:]
            if !rows.isEmpty {
                guard let lookup = SessionLookup(databasePath: profile.databasePath) else { continue }
                var answers: [String: Result<String, Reason>] = [:]
                var cancelled = false
                for (index, row) in rows.enumerated() {
                    if index % 256 == 255, isCancelled() { cancelled = true; break }
                    guard let session = row.session else { left[.sessionGone, default: 0] += 1; continue }
                    let answer = answers[session] ?? {
                        let value = lookup.answer(session: session, resolver: resolver)
                        answers[session] = value
                        return value
                    }()
                    switch answer {
                    case .success(let project): moves.append((row.factID, project))
                    case .failure(let reason): left[reason, default: 0] += 1
                    }
                }
                if cancelled { outcome.cancelled = true; break }
            }
            let finished = rows.count < remaining
            if isCancelled() { outcome.cancelled = true; break }
            var moved = 0
            try store.inTransaction {
                for (factID, project) in moves { moved += try store.fillHermesProject(factID: factID, project: project) }
                if moved > 0 { try store.reconcileProjectNames() }
                state.afterFactID = rows.last?.factID ?? state.afterFactID
                state.done = finished
                state.rowsMoved += moved
                for (reason, count) in left { state.rowsLeft[reason.rawValue, default: 0] += count }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                try store.writeMetadata(key: progressKey(profileID: profile.profileID),
                                        value: String(decoding: try encoder.encode(state), as: UTF8.self))
            }
            remaining -= rows.count
            outcome.rowsChecked += rows.count
            outcome.rowsMoved += moved
            if finished { outcome.profilesFinished += 1 }
            if !rows.isEmpty || finished {
                NSLog("Usage project repair (Hermes, one profile): %@", UsageProjectRepairLog.line(
                    round: moved, left: Dictionary(uniqueKeysWithValues: left.map { ($0.key.rawValue, $0.value) }),
                    sessions: Set(rows.compactMap(\.session)).count, bytes: 0,
                    totals: finished ? (state.rowsMoved, state.rowsLeft) : nil))
            }
        }
        return outcome
    }

    /// Hermes's own session record, looked up by id: never the whole table.
    final class SessionLookup {
        private let db: OpaquePointer
        private let statement: OpaquePointer

        init?(databasePath: String) {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
                  let db = handle else {
                if let handle { sqlite3_close(handle) }
                return nil
            }
            guard let columns = HermesLedgerSourceReader.tableColumns(db, table: "sessions"),
                  columns.contains("id"), columns.contains("cwd") else { sqlite3_close(db); return nil }
            let root = columns.contains("git_repo_root") ? "git_repo_root" : "NULL"
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT cwd, \(root) FROM sessions WHERE id = ?;", -1, &prepared, nil) == SQLITE_OK,
                  let prepared else { sqlite3_close(db); return nil }
            self.db = db
            self.statement = prepared
        }

        deinit {
            sqlite3_finalize(statement)
            sqlite3_close(db)
        }

        func answer(session: String, resolver: UsageProjectResolver) -> Result<String, Reason> {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, session, -1, transient)
            guard sqlite3_step(statement) == SQLITE_ROW else { return .failure(.sessionGone) }
            let cwd = HermesLedgerSourceReader.text(statement, 0)
            let root = HermesLedgerSourceReader.text(statement, 1)
            if let project = resolver.hermesProjectID(forWorkingDirectory: cwd)
                ?? resolver.projectID(forRecordedRepositoryRoot: root) {
                return .success(project)
            }
            guard let cwd, cwd.hasPrefix("/") else { return .failure(.noFolder) }
            return FileManager.default.fileExists(atPath: URL(fileURLWithPath: cwd).standardizedFileURL.path)
                ? .failure(.outsideGit) : .failure(.folderGone)
        }
    }
}

extension UsageLedgerStore {
    /// This machine's Hermes facts of one profile with no project, after
    /// `after` in row-id order. Imported facts are never included.
    func hermesRowsWithoutProject(installationID: String, profileID: String, after: Int64, limit: Int) throws
        -> [(factID: Int64, session: String?)] {
        try withStatement("SELECT fact_id, coalesce(child_session_id, parent_session_id) FROM usage_fact "
            + "WHERE installation_id = ? AND harness = 'hermes' AND profile_id = ? AND project_id IS NULL "
            + "AND source_event_id NOT LIKE 'peer-%' AND fact_id > ? ORDER BY fact_id LIMIT ?;") { statement in
            try bind(statement, 1, installationID)
            try bind(statement, 2, profileID)
            try bindInt64(statement, 3, after)
            try bindInt64(statement, 4, Int64(limit))
            var rows: [(factID: Int64, session: String?)] = []
            while try stepRow(statement) {
                guard let id = columnInt64(statement, 0) else { continue }
                rows.append((id, columnText(statement, 1)))
            }
            return rows
        }
    }

    /// Gives one Hermes fact with no project `project`.
    func fillHermesProject(factID: Int64, project: String) throws -> Int {
        try withStatement("UPDATE usage_fact SET project_id = ? WHERE fact_id = ? AND project_id IS NULL;") { statement in
            try bind(statement, 1, project)
            try bindInt64(statement, 2, factID)
            try stepToCompletion(statement)
            return Int(sqlite3_changes(sqlite3_db_handle(statement)))
        }
    }
}
