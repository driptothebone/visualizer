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
/// The ledger is walked in row-id windows up to the last row that existed when
/// the repair began (later rows were written by this build). A window is read
/// by row id, never by session (there is no session index), and rows move by
/// row id. Bounded per round: at most `maximumWindowsPerRound` windows of
/// `defaultWindowRows` ids, `defaultMaximumSessionsPerRound` sessions, about
/// `defaultMaximumRowsMovedPerRound` rows moved and `byteBudget` transcript bytes (a
/// hard limit: a larger session is read across rounds, its read position and
/// the repositories seen so far kept in `progressKey`, never a path). A
/// session stops being read once every folder name in it is decided to stay.
/// Cancellable between sessions and between reads; a cancelled round commits
/// nothing. When the last window is done it records `done` and never runs
/// again. Counts, money, revisions and cursors are untouched: only
/// `project_id` changes.
///
/// #176: a recorded folder that is gone moves only when T3 Code's own records
/// name that exact folder as a worktree of one project whose checkout exists
/// and resolves through Git now (`UsageProjectResolver.t3WorktreeAnswer`). T3
/// Code's records are read at most once per round, and only when a gone
/// folder needs them. A ledger whose repair began before T3 Code's records
/// were consulted, or that met a gone folder while they could not be read,
/// gets one more walk (`t3ProgressKey`) once the first is done. It reads only
/// sessions with a folder name T3 Code records (the name only selects what to
/// read; the move still needs the exact folder in the transcript), and waits
/// quietly while T3 Code's database cannot be read. With no T3 Code database
/// at all it is done at once.
///
/// #195: a row whose session has no transcript left moves only through T3
/// Code's own exact link (`T3SessionLinks`): the session's id, of the same
/// tool, strongly linked to exactly one T3 thread (archived or deleted too),
/// whose worktree folder's base name is the row's label, and which T3 Code's
/// worktree records give one project whose checkout exists and resolves
/// through Git now (`t3WorktreeAnswer`). #195 reviews: that thread's folder
/// is today's, so the session must be shown to have run there: T3 Code's
/// fingerprint shape in the folder's name (a thread's checkpoint scope is
/// rewritten when it moves, so it cannot show that); the checkout's
/// repository must hold T3 Code's checkpoints of every thread with a run
/// that names the folder, of every run (`T3WorktreeEvidence`; a folder's
/// path or Git's worktree list proves nothing: another repository at the
/// same path gets the same folder), and the session's own thread must be
/// one of them, the checkout walked on disk now, as every rewrite here
/// does. Visualizer's own saved record of that exact folder can only veto:
/// it is kept by path, and a repository put at the old checkout's path
/// later gets the same folder name, so a record naming another repository
/// leaves the row, and a record alone moves nothing. Each label of a session is decided on its own. A sub-agent session with no link of its own is decided by its
/// parent session's link (`parent_session_id`, same tool, one level only),
/// under the same rules; rows with different parents are decided apart. An
/// own link, even one that fails a rule, always decides. Every walk this
/// build runs consults the links for such rows, and
/// records from which row id it did (`State.linksFrom`). Once the walks are
/// done, rows no walk covered that way (a repair finished, or begun, by an
/// earlier build) get one more walk (`linksProgressKey`) that looks only at
/// sessions with no transcript, under the same limits. It waits quietly while
/// T3 Code's database cannot be read; with none, it tries again at the next
/// app starts like the T3 Code walk (the starts that walk counted included).
/// A walk that met such rows with no T3 Code database (`linksMissed`) leaves
/// them to that walk too, so a repair begun without T3 Code still looks again.
///
/// #200: a folder's repository counts only for a session that ran there
/// after the folder joined it (`UsageProjectResolver.durableAnswer`, dated
/// by the directory's first transcript line). A linked worktree's start is
/// when Git wrote its files; a saved record covers sessions up to when a walk
/// last found it; a record from before #200, or a line with no time, shows
/// nothing alone. Such a folder can still be shown by T3 Code's checkpoints
/// (the worktree's own folder for one inside it); otherwise the row stays,
/// counted as `worktreeNewer` or `worktreeUnproven`.
public enum CLILedgerProjectRepair {
    static let progressKey = "cli_project_repair.v1"
    static let t3ProgressKey = "cli_project_repair.t3.v1"
    static let linksProgressKey = "cli_project_repair.t3links.v1"
    public static let defaultByteBudget: Int64 = CLILedgerTiming.roundByteBudget
    public static let defaultMaximumSessionsPerRound = 256
    public static let defaultMaximumRowsMovedPerRound = 200
    public static let defaultWindowRows: Int64 = 20_000
    static let maximumWindowsPerRound = 5
    static let chunkBytes: Int64 = 4 * 1024 * 1024

    /// Why a (session, project) pair was left as it was.
    public enum Reason: String, Codable, CaseIterable, Sendable {
        case temporaryFolder, alreadyRepository, noTranscript, noMatchingFolder,
             folderGone, outsideGit, ambiguous, cutShort
        /// #176: T3 Code names the gone folder, but its project's checkout is
        /// gone or no longer resolves through Git.
        case t3CheckoutGone
        /// #176: T3 Code names the gone folder for two or more projects.
        case t3ReusedPath
        /// #195: no transcript, and T3 Code links the session to two or more threads.
        case t3ManyThreads
        /// #195: no transcript, and the one linked thread's worktree folder has
        /// another name than the row (or it names none).
        case t3OtherFolder
        /// #195: no transcript, and nothing shows the session ran in the
        /// thread's current folder (its name has no T3 Code fingerprint
        /// shape, or the thread has no run there).
        case t3FolderUnproven
        /// #195: nothing shows the folder belongs to the repository its T3
        /// project's checkout resolves to today (`T3WorktreeEvidence`).
        case t3RepositoryUnproven
        /// #195: T3 Code's checkpoints show the folder belongs to one
        /// repository, but visualizer's own saved record of that exact folder
        /// names another: a path does not say which of them it was.
        case t3RecordedElsewhere
        /// #200: the folder became its repository's linked worktree after
        /// the session was first seen there.
        case worktreeNewer
        /// #200: nothing shows which repository the folder was in when the
        /// session was there (`UsageProjectResolver.DurableAnswer.unproven`).
        case worktreeUnproven
    }

    public struct Totals: Codable, Equatable, Sendable {
        public var rowsMoved = 0
        /// #176: of `rowsMoved`, rows whose folder only T3 Code's records named.
        public var rowsMovedByT3: Int?
        /// #195: rows with no transcript moved by T3 Code's session link.
        public var rowsMovedBySessionLink: Int?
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
        /// How long the round held the ledger's write lock.
        public var lockSeconds: TimeInterval = 0
    }

    struct Evidence: Codable, Equatable {
        var names: Set<String> = []
        var gone = false
        var outsideGit = false
        /// #176 (optional: a scan saved by an earlier build decodes as before).
        /// Repositories only T3 Code's records named.
        var t3Names: Set<String>?
        var t3CheckoutGone: Bool?
        var t3ReusedPath: Bool?
        /// #195: T3 Code names the gone folder, but nothing shows it belongs to that repository.
        var t3Unproven: Bool?
        /// #200: a folder with the name became its repository's after the session was there.
        var newer: Bool?
        /// #200: nothing shows which repository a folder with the name was in then.
        var unproven: Bool?

        /// Nothing read later can make this folder name move.
        var settled: Bool {
            gone || outsideGit || names.count > 1 || t3CheckoutGone == true || t3ReusedPath == true || t3Unproven == true
                || newer == true || unproven == true
        }
    }

    /// The session being read across rounds.
    struct Scan: Codable, Equatable {
        var harness: String
        var sessionID: String
        /// The folder names it gathers evidence for: a different set restarts it.
        var labels: [String] = []
        var fileIndex = 0
        var fileCursor: String?
        var offset: Int64 = 0
        var evidence: [String: Evidence] = [:]
    }

    struct State: Codable, Equatable {
        var done = false
        /// The last row id when the repair began; later rows are this build's.
        var end: Int64?
        /// Rows after this id are still to do.
        var windowStart: Int64 = 0
        /// Within the window: sessions up to this key are done.
        var afterKey: String?
        var scan: Scan?
        var totals = Totals()
        /// #176: this walk consulted T3 Code's records from its first round.
        var t3FromStart: Bool?
        /// #176: a gone folder was decided while T3 Code's records could not be read.
        var t3Missed: Bool?
        /// #176, the T3 Code walk: app starts that found no T3 Code database.
        var absentStarts: Int?
        /// #195: this walk consulted T3 Code's session links for rows with no
        /// transcript after this row id (0: from its first round).
        var linksFrom: Int64?
        /// #195: a row with no transcript was decided while T3 Code's records
        /// could not be read.
        var linksMissed: Bool?
    }

    /// #176: the T3 Code walk gives up on a missing database after this many app starts.
    static let maximumAbsentStarts = 3
    /// Walks (ledger and key) that found no T3 Code database in this process.
    private static let absentLock = NSLock()
    nonisolated(unsafe) private static var absentThisProcess: Set<String> = []
    /// Tests: a new app start.
    static func forgetAbsentChecks() { absentLock.lock(); absentThisProcess.removeAll(); absentLock.unlock() }

    struct Candidate: Equatable {
        let harness: String
        let sessionID: String
        /// Row ids by project.
        var rows: [String: [Int64]]
        /// #195: the parent session (`parent_session_id`) of rows that name one, by row id.
        var parents: [Int64: String] = [:]
        var key: String { harness + "\u{1F}" + sessionID }
    }

    /// #176, #195: a walk that found no T3 Code database. T3 Code may be
    /// replacing its file, or be installed later: the walk tries again at the
    /// next app start and gives up after `maximumAbsentStarts` starts, counting
    /// at least `counted` (starts another walk already counted). Within one
    /// start, nothing more. `finished` is true when nothing more is to be
    /// done in this start.
    static func absentStart(store: UsageLedgerStore, key: String, counted: Int = 0, walkName: String,
                            isCancelled: () -> Bool) throws -> (outcome: Outcome, state: State) {
        var outcome = Outcome()
        var state = try loadState(store, key: key)
        absentLock.lock()
        let seen = !absentThisProcess.insert(store.path + "\u{1F}" + key).inserted
        absentLock.unlock()
        if seen { outcome.finished = true; return (outcome, state) }
        if isCancelled() { outcome.cancelled = true; return (outcome, state) }
        state.absentStarts = max((state.absentStarts ?? 0) + 1, counted)
        if state.absentStarts! >= maximumAbsentStarts { state.done = true }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try store.writeMetadata(key: key, value: String(decoding: try encoder.encode(state), as: UTF8.self))
        outcome.finished = true
        if state.done { NSLog("%@: finished, no T3 Code records on this machine", walkName) }
        return (outcome, state)
    }

    /// Whether the repair has finished on this ledger.
    public static func isDone(store: UsageLedgerStore) -> Bool {
        guard let first = try? loadState(store), first.done else { return false }
        var t3: State?
        if needsT3Walk(first) {
            guard let state = try? loadState(store, key: t3ProgressKey), state.done else { return false }
            t3 = state
        }
        guard linksPassEnd(first: first, t3: t3) != nil else { return true }
        return (try? loadState(store, key: linksProgressKey).done) == true
    }

    /// #195: the last row id the session-link walk must cover (`Int64.max`:
    /// every row when it starts), or nil when the finished walks already
    /// consulted the links for every row. A walk covers the rows after its
    /// `linksFrom`, unless it missed T3 Code's records; rows up to the lowest
    /// such id are covered by none. `t3` is the T3 Code walk, when it runs.
    static func linksPassEnd(first: State, t3: State?) -> Int64? {
        let covered = ([first] + (t3.map { [$0] } ?? [])).compactMap { $0.linksMissed == true ? nil : $0.linksFrom }
        guard let from = covered.min() else { return Int64.max }
        return from > 0 ? from : nil
    }

    static func loadState(_ store: UsageLedgerStore, key: String = progressKey) throws -> State {
        guard let value = try store.metadataValue(forKey: key),
              let state = try? JSONDecoder().decode(State.self, from: Data(value.utf8)) else { return State() }
        return state
    }

    /// #176: the first walk may have left rows T3 Code's records could move.
    static func needsT3Walk(_ first: State) -> Bool {
        first.t3FromStart != true || first.t3Missed == true
    }

    public static func run(
        store: UsageLedgerStore,
        files: [CLILedgerSourceFile],
        installationID: String,
        byteBudget: Int64 = defaultByteBudget,
        maximumSessions: Int = defaultMaximumSessionsPerRound,
        maximumRowsMoved: Int = defaultMaximumRowsMovedPerRound,
        windowRows: Int64 = defaultWindowRows,
        resolver: UsageProjectResolver = .shared,
        isCancelled: () -> Bool = { false }
    ) throws -> Outcome {
        let first = try loadState(store)
        if !first.done {
            return try walk(store: store, key: progressKey, labels: nil, files: files, installationID: installationID,
                            byteBudget: byteBudget, maximumSessions: maximumSessions, maximumRowsMoved: maximumRowsMoved,
                            windowRows: windowRows, resolver: resolver, isCancelled: isCancelled)
        }
        var outcome = Outcome()
        outcome.finished = true
        var t3: State?
        if needsT3Walk(first) {
            var state = try loadState(store, key: t3ProgressKey)
            if !state.done {
                outcome.finished = false
                let snapshot = resolver.t3Snapshot()
                switch snapshot.availability {
                case .unreadable:
                    // Quiet: the cached answer is asked again after its rest.
                    return outcome
                case .absent:
                    let absent = try absentStart(store: store, key: t3ProgressKey,
                                                 walkName: "Usage project repair (Claude Code, Codex; T3 Code worktrees)",
                                                 isCancelled: isCancelled)
                    guard absent.state.done, !absent.outcome.cancelled else { return absent.outcome }
                    state = absent.state
                case .read:
                    return try walk(store: store, key: t3ProgressKey, labels: snapshot.folderLabels.subtracting(["tmp"]), snapshot: snapshot,
                                    files: files, installationID: installationID,
                                    byteBudget: byteBudget, maximumSessions: maximumSessions, maximumRowsMoved: maximumRowsMoved,
                                    windowRows: windowRows, resolver: resolver, isCancelled: isCancelled)
                }
            }
            t3 = state
        }
        // #195: rows with no transcript that no walk checked against T3 Code's session links.
        guard let through = linksPassEnd(first: first, t3: t3) else { return outcome }
        if try loadState(store, key: linksProgressKey).done { return outcome }
        outcome.finished = false
        let links = resolver.t3Worktrees.sessionLinks.snapshot()
        switch links.availability {
        case .unreadable:
            // Quiet: asked again after the cached answer's rest.
            return outcome
        case .absent:
            // As the T3 Code walk; the starts it counted without a database count here.
            let counted = t3.flatMap { $0.end == nil ? $0.absentStarts : nil } ?? 0
            return try absentStart(store: store, key: linksProgressKey, counted: counted,
                                   walkName: "Usage project repair (Claude Code, Codex; T3 Code session links)",
                                   isCancelled: isCancelled).outcome
        case .read:
            let records = resolver.t3Snapshot()
            if records.availability == .unreadable { return outcome }
            return try walk(store: store, key: linksProgressKey, labels: nil, snapshot: records, links: links,
                            noTranscriptOnly: true, through: through == Int64.max ? nil : through,
                            files: files, installationID: installationID,
                            byteBudget: byteBudget, maximumSessions: maximumSessions, maximumRowsMoved: maximumRowsMoved,
                            windowRows: windowRows, resolver: resolver, isCancelled: isCancelled)
        }
    }

    /// One round of one walk. `labels`, when given, limits the walk to rows
    /// under those folder names (the T3 Code walk); others are not counted.
    /// `noTranscriptOnly` (the session-link walk) looks only at sessions with
    /// no transcript; `through` caps the last row id it covers.
    static func walk(
        store: UsageLedgerStore, key: String, labels only: Set<String>?, snapshot given: T3WorktreeProjects.Snapshot? = nil,
        links givenLinks: T3SessionLinks.Snapshot? = nil, noTranscriptOnly: Bool = false, through: Int64? = nil,
        files: [CLILedgerSourceFile], installationID: String, byteBudget: Int64, maximumSessions: Int,
        maximumRowsMoved: Int, windowRows: Int64, resolver: UsageProjectResolver, isCancelled: () -> Bool
    ) throws -> Outcome {
        var outcome = Outcome()
        var state = try loadState(store, key: key)
        if state.done { outcome.finished = true; return outcome }
        let end: Int64
        if let saved = state.end { end = saved } else {
            end = min(try store.lastFactID(), through ?? Int64.max); state.end = end
            // A walk this build starts consults T3 Code's records, and (#195)
            // its session links, from its first round.
            state.t3FromStart = true
            state.linksFrom = 0
        }
        if state.linksFrom == nil {
            // #195: a walk an earlier build began consults the links from
            // here on; sessions already done in this window are not.
            state.linksFrom = state.afterKey == nil ? state.windowStart : min(end, state.windowStart + max(1, windowRows))
        }
        // Read at most once per round, and only when a gone folder needs it.
        var snapshot = given
        func t3() -> T3WorktreeProjects.Snapshot {
            if let snapshot { return snapshot }
            let taken = resolver.t3Snapshot()
            snapshot = taken
            return taken
        }
        var linkSnapshot = givenLinks
        func links() -> T3SessionLinks.Snapshot {
            if let linkSnapshot { return linkSnapshot }
            let taken = resolver.t3Worktrees.sessionLinks.snapshot()
            linkSnapshot = taken
            return taken
        }
        /// #195: the rows of a label of a session with no transcript, by T3
        /// Code's exact link: the session's own when it has one (even one
        /// that fails a rule), else each parent's for the rows naming it (one
        /// level). Each group: the repository to move to, or why it stays.
        func linked(_ candidate: Candidate, label: String, rows: [Int64]) -> [(rows: [Int64], name: String?, reason: Reason?)] {
            let records = links()
            guard records.availability == .read else {
                // Unreadable or absent: the session-link pass looks again later.
                state.linksMissed = true
                return [(rows, nil, .noTranscript)]
            }
            if let own = records.link(harness: candidate.harness, sessionID: candidate.sessionID) {
                let answer = decide(own, label: label)
                return [(rows, answer.name, answer.reason)]
            }
            var byParent: [String: [Int64]] = [:]
            var none: [Int64] = []
            for id in rows {
                if let parent = candidate.parents[id] { byParent[parent, default: []].append(id) } else { none.append(id) }
            }
            var groups: [(rows: [Int64], name: String?, reason: Reason?)] = none.isEmpty ? [] : [(none, nil, .noTranscript)]
            for parent in byParent.keys.sorted() {
                let ids = byParent[parent] ?? []
                guard let link = records.link(harness: candidate.harness, sessionID: parent) else {
                    groups.append((ids, nil, .noTranscript)); continue
                }
                let answer = decide(link, label: label)
                groups.append((ids, answer.name, answer.reason))
            }
            return groups
        }
        /// One link against one label: every rule must hold.
        func decide(_ link: T3SessionLinks.Link, label: String) -> (name: String?, reason: Reason?) {
            guard link.threads == 1 else { return (nil, .t3ManyThreads) }
            guard let folder = link.worktree, PathFormatting.projectLabel(fromWorkingDirectory: folder) == label else {
                return (nil, .t3OtherFolder)
            }
            // The thread's folder is today's: the session ran there only if its
            // name carries T3's fingerprint. Its checkpoint scope cannot show
            // it: T3 Code rewrites that scope's folder at the next run.
            guard T3WorktreeEvidence.hasFingerprintShape(URL(fileURLWithPath: folder).lastPathComponent) else {
                return (nil, .t3FolderUnproven)
            }
            let worktrees = t3()
            // The session's own thread must be one shown to have run there.
            switch resolver.t3WorktreeAnswer(forGoneDirectory: folder, in: worktrees, durable: true, thread: link.thread ?? "") {
            case .repository(let name):
                // Visualizer's own record of that exact folder can only veto:
                // it names a path, and a later repository at the old
                // checkout's path gets the same folder (review 4).
                if let saved = resolver.recordedRepository(forFolder: folder), saved != name {
                    return (nil, .t3RecordedElsewhere)
                }
                return (name, nil)
            case .checkoutGone: return (nil, .t3CheckoutGone)
            case .reusedPath: return (nil, .t3ReusedPath)
            case .notEstablished:
                if case .repository = resolver.t3WorktreeAnswer(forGoneDirectory: folder, in: worktrees, durable: true) {
                    return (nil, .t3FolderUnproven)
                }
                return (nil, .t3RepositoryUnproven)
            case .unavailable:
                if worktrees.availability == .unreadable { state.linksMissed = true }
                return (nil, .noTranscript)
            case .notNamed: return (nil, .noTranscript)
            }
        }
        var bySession: [String: [CLILedgerSourceFile]] = [:]
        for file in files { bySession[file.lane.harness.rawValue + "\u{1F}" + file.sessionID, default: []].append(file) }

        var moves: [(ids: [Int64], label: String, name: String, byT3: Bool, byLink: Bool)] = []
        var plannedRows = 0
        var roundTotals = Totals()
        var budget = max(0, byteBudget)
        var windows = 0
        round: while state.windowStart < end, windows < maximumWindowsPerRound {
            windows += 1
            let windowEnd = min(end, state.windowStart + max(1, windowRows))
            let candidates = try store.projectRepairCandidates(installationID: installationID,
                                                               after: state.windowStart, through: windowEnd)
            for candidate in candidates where state.afterKey.map({ candidate.key > $0 }) ?? true {
                if outcome.sessionsChecked >= max(1, maximumSessions) || plannedRows >= max(1, maximumRowsMoved)
                    || budget <= 0 { break round }
                if isCancelled() { outcome.cancelled = true; return outcome }
                let sessionFiles = (bySession[candidate.key] ?? []).sorted { $0.cursorID < $1.cursorID }
                // The session-link walk looks only at sessions with no transcript.
                if noTranscriptOnly, !sessionFiles.isEmpty { state.afterKey = candidate.key; continue }
                var left: [Reason: Int] = [:]
                var labels: Set<String> = []
                for (label, rows) in candidate.rows {
                    if let only, !only.contains(label) { continue }
                    if label == "tmp" { left[.temporaryFolder, default: 0] += rows.count }
                    else if resolver.knownProject(label) != nil { left[.alreadyRepository, default: 0] += rows.count }
                    else { labels.insert(label) }
                }
                // The T3 Code walk looks only at the names it may move.
                if only != nil, labels.isEmpty, left.isEmpty { state.afterKey = candidate.key; continue }
                let sorted = labels.sorted()
                var scan = state.scan.flatMap {
                    $0.harness == candidate.harness && $0.sessionID == candidate.sessionID && $0.labels == sorted ? $0 : nil
                } ?? Scan(harness: candidate.harness, sessionID: candidate.sessionID, labels: sorted)
                var cutShort = false
                func settled() -> Bool { labels.allSatisfy { scan.evidence[$0]?.settled == true } }
                if !labels.isEmpty, !sessionFiles.isEmpty, !settled() {
                    // A file list that changed since the scan began restarts it.
                    if scan.fileIndex >= sessionFiles.count
                        || (scan.fileCursor != nil && scan.fileCursor != sessionFiles[scan.fileIndex].cursorID) {
                        scan = Scan(harness: candidate.harness, sessionID: candidate.sessionID, labels: sorted)
                    }
                    while scan.fileIndex < sessionFiles.count {
                        let file = sessionFiles[scan.fileIndex]
                        scan.fileCursor = file.cursorID
                        let from = scan.offset
                        let read = workingDirectories(in: file, from: from, budget: budget,
                                                      fullBudget: budget == byteBudget, isCancelled: isCancelled) { directory, seenAt in
                            guard let label = PathFormatting.projectLabel(fromWorkingDirectory: directory),
                                  labels.contains(label) else { return settled() }
                            // A rewrite of saved usage: the disk now, never a
                            // cached answer, and (#200) only what shows the
                            // folder's repository when the session was there.
                            let (answer, root) = resolver.durableLookup(forWorkingDirectory: directory, seenAt: seenAt)
                            if case .repository(let name) = answer {
                                scan.evidence[label, default: Evidence()].names.insert(name)
                                return settled()
                            }
                            if answer == .none,
                               FileManager.default.fileExists(atPath: URL(fileURLWithPath: directory).standardizedFileURL.path) {
                                scan.evidence[label, default: Evidence()].outsideGit = true
                                return settled()
                            }
                            // #176: T3 Code's own record of this exact gone
                            // folder. #200: also of a folder on disk (its
                            // worktree's folder, which T3 Code records) whose
                            // repository then is not shown otherwise: T3
                            // Code's checkpoints show it for every run there.
                            let records = t3()
                            switch resolver.t3WorktreeAnswer(forGoneDirectory: root ?? directory, in: records, durable: true) {
                            case .repository(let name):
                                scan.evidence[label, default: Evidence()].names.insert(name)
                                scan.evidence[label, default: Evidence()].t3Names = (scan.evidence[label]?.t3Names ?? []).union([name])
                            case _ where answer == .newer:
                                scan.evidence[label, default: Evidence()].newer = true
                            case _ where answer == .unproven:
                                scan.evidence[label, default: Evidence()].unproven = true
                            case .checkoutGone:
                                scan.evidence[label, default: Evidence()].t3CheckoutGone = true
                            case .reusedPath:
                                scan.evidence[label, default: Evidence()].t3ReusedPath = true
                            case .notEstablished:
                                scan.evidence[label, default: Evidence()].t3Unproven = true
                            case .unavailable:
                                if records.availability == .unreadable { state.t3Missed = true }
                                scan.evidence[label, default: Evidence()].gone = true
                            case .notNamed:
                                scan.evidence[label, default: Evidence()].gone = true
                            }
                            return settled()
                        }
                        budget -= read.bytes
                        outcome.bytesRead += read.bytes
                        roundTotals.bytesRead += read.bytes
                        if read.cancelled { outcome.cancelled = true; return outcome }
                        if read.settled { break }
                        if read.cutShort { cutShort = true; break }
                        if !read.reachedEnd {
                            scan.offset = read.offset
                            state.scan = scan
                            break round
                        }
                        scan.fileIndex += 1
                        scan.offset = 0
                    }
                }
                // The whole session was read, every name in it is decided, or
                // there was nothing to read.
                func settle(_ rows: [Int64], label: String, name: String?, reason: Reason?, byT3: Bool, byLink: Bool) {
                    if let reason { left[reason, default: 0] += rows.count }
                    else if let name {
                        if name == label { left[.alreadyRepository, default: 0] += rows.count }
                        else {
                            moves.append((rows, label, name, byT3, byLink))
                            plannedRows += rows.count
                        }
                    }
                }
                for label in sorted {
                    let rows = candidate.rows[label] ?? []
                    if sessionFiles.isEmpty {
                        // #195: each label on its own, by T3 Code's exact session link.
                        for group in linked(candidate, label: label, rows: rows) {
                            settle(group.rows, label: label, name: group.name, reason: group.reason, byT3: false, byLink: true)
                        }
                        continue
                    }
                    let evidence = scan.evidence[label] ?? Evidence()
                    let reason: Reason?
                    if evidence.gone { reason = .folderGone }
                    else if evidence.t3ReusedPath == true { reason = .t3ReusedPath }
                    else if evidence.t3CheckoutGone == true { reason = .t3CheckoutGone }
                    else if evidence.t3Unproven == true { reason = .t3RepositoryUnproven }
                    else if evidence.newer == true { reason = .worktreeNewer }
                    else if evidence.unproven == true { reason = .worktreeUnproven }
                    else if evidence.outsideGit { reason = .outsideGit }
                    else if evidence.names.count > 1 { reason = .ambiguous }
                    else if cutShort { reason = .cutShort }
                    else if evidence.names.isEmpty { reason = .noMatchingFolder }
                    else { reason = nil }
                    let name = evidence.names.first
                    settle(rows, label: label, name: name, reason: reason,
                           byT3: name.map { evidence.t3Names?.contains($0) == true } ?? false, byLink: false)
                }
                for (reason, rows) in left { roundTotals.rowsLeft[reason.rawValue, default: 0] += rows }
                roundTotals.sessionsChecked += 1
                outcome.sessionsChecked += 1
                state.scan = nil
                state.afterKey = candidate.key
            }
            state.windowStart = windowEnd
            state.afterKey = nil
        }
        if state.windowStart >= end { state.done = true }
        if isCancelled() { outcome.cancelled = true; return outcome }
        let locked = Date()
        try store.inTransaction {
            for move in moves {
                for id in move.ids {
                    let moved = try store.moveProject(factID: id, from: move.label, to: move.name)
                    roundTotals.rowsMoved += moved
                    if move.byT3 { roundTotals.rowsMovedByT3 = (roundTotals.rowsMovedByT3 ?? 0) + moved }
                    if move.byLink { roundTotals.rowsMovedBySessionLink = (roundTotals.rowsMovedBySessionLink ?? 0) + moved }
                }
            }
            if !moves.isEmpty { try store.reconcileProjectNames() }
            state.totals.rowsMoved += roundTotals.rowsMoved
            if let byT3 = roundTotals.rowsMovedByT3 { state.totals.rowsMovedByT3 = (state.totals.rowsMovedByT3 ?? 0) + byT3 }
            if let byLink = roundTotals.rowsMovedBySessionLink {
                state.totals.rowsMovedBySessionLink = (state.totals.rowsMovedBySessionLink ?? 0) + byLink
            }
            state.totals.sessionsChecked += roundTotals.sessionsChecked
            state.totals.bytesRead += roundTotals.bytesRead
            for (reason, rows) in roundTotals.rowsLeft { state.totals.rowsLeft[reason, default: 0] += rows }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try store.writeMetadata(key: key, value: String(decoding: try encoder.encode(state), as: UTF8.self))
        }
        outcome.lockSeconds = Date().timeIntervalSince(locked)
        outcome.rowsMoved = roundTotals.rowsMoved
        // A walk is finished for the caller only when no other walk follows.
        outcome.finished = state.done && isDone(store: store)
        if roundTotals.sessionsChecked > 0 || state.done {
            let walkName = key == progressKey ? "Usage project repair (Claude Code, Codex): %@"
                : key == t3ProgressKey ? "Usage project repair (Claude Code, Codex; T3 Code worktrees): %@"
                : "Usage project repair (Claude Code, Codex; T3 Code session links): %@"
            NSLog(walkName, UsageProjectRepairLog.line(
                      round: roundTotals.rowsMoved, left: roundTotals.rowsLeft, sessions: roundTotals.sessionsChecked,
                      bytes: roundTotals.bytesRead, byT3: roundTotals.rowsMovedByT3, byLink: roundTotals.rowsMovedBySessionLink,
                      totals: state.done ? (state.totals.rowsMoved, state.totals.rowsLeft, state.totals.rowsMovedByT3) : nil,
                      totalByLink: state.totals.rowsMovedBySessionLink))
        }
        return outcome
    }

    static let marker = Data("\"cwd\"".utf8)

    struct Read {
        var bytes: Int64 = 0
        /// The byte after the last whole line read.
        var offset: Int64
        var reachedEnd = false
        /// `visit` said every folder name is decided: the rest need not be read.
        var settled = false
        /// One line is longer than a whole round's budget: it can never be read.
        var cutShort = false
        var cancelled = false
    }

    /// Reads the working directories recorded from `offset` on, at most
    /// `budget` bytes, in whole lines, handing each new one to `visit` with
    /// the time of the line it is first seen on in this read (#200: nil when
    /// that line has none, which shows nothing); it stops after the chunk in
    /// which `visit` returns true. Only the fields the importer reads count.
    static func workingDirectories(in file: CLILedgerSourceFile, from offset: Int64, budget: Int64,
                                   fullBudget: Bool, isCancelled: () -> Bool,
                                   visit: (String, Int64?) -> Bool) -> Read {
        var read = Read(offset: offset)
        guard budget > 0 else { return read }
        guard let handle = FileHandle(forReadingAtPath: file.path) else { read.reachedEnd = true; return read }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: UInt64(max(0, offset))) } catch { read.reachedEnd = true; return read }
        var seen: Set<String> = []
        func take(_ line: Data) {
            guard line.range(of: marker) != nil,
                  let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
            let cwd: String?
            var at = CLILedgerText.timestampMs(json["timestamp"])
            switch file.lane {
            case .claudeCode:
                cwd = json["cwd"] as? String
            case .codexCLI:
                let type = json["type"] as? String
                let payload = json["payload"] as? [String: Any]
                cwd = type == "session_meta" || type == "turn_context" ? payload?["cwd"] as? String : nil
                at = at ?? CLILedgerText.timestampMs(payload?["timestamp"])
            }
            // Lines are in time order: a folder's first line is its earliest.
            if let cwd, seen.insert(cwd).inserted, visit(cwd, at) { read.settled = true }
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
            if read.settled { return read }
        }
        // Budget spent. A line that filled a whole round's budget never fits.
        if fullBudget, read.offset == offset { read.cutShort = true }
        return read
    }
}

/// The repairs' statements on `usage_fact`, named so tests can check their
/// query plans: every one reaches rows by primary key or an index, never by
/// scanning the table (there is no session index).
enum UsageProjectRepairSQL {
    /// One row-id window (the `+` keeps every other index out).
    static let candidates = "SELECT fact_id, harness, child_session_id, project_id, parent_session_id FROM usage_fact "
        + "WHERE fact_id > ?2 AND fact_id <= ?3 AND +installation_id = ?1 AND +harness IN ('claudeCode','codexCLI') "
        + "AND +period_grain = 'day' AND source_event_id NOT LIKE 'peer-%' AND +project_id IS NOT NULL "
        + "AND child_session_id IS NOT NULL ORDER BY fact_id;"
    static let move = "UPDATE usage_fact SET project_id = ? WHERE fact_id = ? AND project_id = ?;"
    static let hermesRows = "SELECT fact_id, coalesce(child_session_id, parent_session_id) FROM usage_fact "
        + "WHERE installation_id = ? AND harness = 'hermes' AND profile_id = ? AND project_id IS NULL "
        + "AND source_event_id NOT LIKE 'peer-%' AND fact_id > ? ORDER BY fact_id LIMIT ?;"
    static let hermesFill = "UPDATE usage_fact SET project_id = ? WHERE fact_id = ? AND project_id IS NULL;"
}

/// One log line of counts. Never a name or a path.
enum UsageProjectRepairLog {
    static func line(round moved: Int, left: [String: Int], sessions: Int, bytes: Int64, byT3: Int? = nil, byLink: Int? = nil,
                     totals: (moved: Int, left: [String: Int], byT3: Int?)?, totalByLink: Int? = nil) -> String {
        func describe(_ left: [String: Int]) -> String {
            left.isEmpty ? "none" : left.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        }
        func t3(_ rows: Int?, _ links: Int?) -> String {
            let parts = [rows.map { "\($0) by T3 Code records" }, links.map { "\($0) by T3 Code session links" }].compactMap { $0 }
            return parts.isEmpty ? "" : " (" + parts.joined(separator: ", ") + ")"
        }
        var text = "this round \(moved) rows moved\(t3(byT3, byLink)), left: \(describe(left)) (\(sessions) sessions, \(bytes) bytes read)"
        if let totals {
            text += "; finished: \(totals.moved) rows moved in all\(t3(totals.byT3, totalByLink)), left: \(describe(totals.left))"
        }
        return text
    }
}

extension UsageLedgerStore {
    /// This machine's Claude Code and Codex day facts with a project and a
    /// session, with ids in (`after`, `through`], grouped by session in key
    /// order. Read by row id (the `+` keeps every other index out): a window
    /// costs its own rows, never the table. Imported facts (another
    /// installation, or `peer-`) are never candidates.
    func projectRepairCandidates(installationID: String, after: Int64, through: Int64) throws
        -> [CLILedgerProjectRepair.Candidate] {
        try withStatement(UsageProjectRepairSQL.candidates) { statement in
            try bind(statement, 1, installationID)
            try bindInt64(statement, 2, after)
            try bindInt64(statement, 3, through)
            var bySession: [String: CLILedgerProjectRepair.Candidate] = [:]
            while try stepRow(statement) {
                guard let id = columnInt64(statement, 0), let harness = columnText(statement, 1),
                      let session = columnText(statement, 2), let project = columnText(statement, 3) else { continue }
                let key = harness + "\u{1F}" + session
                bySession[key, default: .init(harness: harness, sessionID: session, rows: [:])].rows[project, default: []].append(id)
                if let parent = columnText(statement, 4) { bySession[key]?.parents[id] = parent }
            }
            return bySession.keys.sorted().compactMap { bySession[$0] }
        }
    }

    /// The highest row id, 0 when there is none.
    func lastFactID() throws -> Int64 {
        try withStatement("SELECT coalesce(max(fact_id), 0) FROM usage_fact;") { statement in
            try stepRow(statement) ? columnInt64(statement, 0) ?? 0 : 0
        }
    }

    /// Moves one day fact from `label` to `name`, by its id. Attribution only.
    func moveProject(factID: Int64, from label: String, to name: String) throws -> Int {
        try withStatement(UsageProjectRepairSQL.move) { statement in
            try bind(statement, 1, name)
            try bindInt64(statement, 2, factID)
            try bind(statement, 3, label)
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
/// Cancellable between profiles and every 64 lookups; a cancelled profile
/// commits nothing. A profile whose database cannot be read (it cannot be
/// opened, or has no `cwd` column) rests until `unavailableRetry` has passed
/// or the app starts again, so it is not queried every round.
public enum HermesProjectRepair {
    static let progressPrefix = "hermes_project_repair.v1."
    public static let defaultMaximumRowsPerRound = 200
    static let unavailableRetry: TimeInterval = 6 * 60 * 60

    /// Profiles whose database could not be read, by progress key: until when
    /// they rest. Memory only, so a new start retries them.
    final class Resting: @unchecked Sendable {
        private let lock = NSLock()
        private var until: [String: Date] = [:]
        func isResting(_ key: String, now: Date = Date()) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return (until[key] ?? .distantPast) > now
        }
        func rest(_ key: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            until[key] = now.addingTimeInterval(unavailableRetry)
        }
        func forgetAll() {
            lock.lock(); defer { lock.unlock() }
            until = [:]
        }
    }
    static let resting = Resting()

    public enum Reason: String, CaseIterable, Sendable, Error {
        case sessionGone, noFolder, folderGone, outsideGit
        /// #200: as the Claude Code and Codex repair's reasons of these names.
        case worktreeNewer, worktreeUnproven
    }

    public struct Outcome: Equatable, Sendable {
        public var profilesFinished = 0
        public var rowsChecked = 0
        public var rowsMoved = 0
        public var cancelled = false
        /// How long the round held the ledger's write lock, all profiles together.
        public var lockSeconds: TimeInterval = 0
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
        profileIDs.contains {
            !resting.isResting(progressKey(profileID: $0)) && (try? loadState(store, profileID: $0).done) != true
        }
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
            guard !state.done, !resting.isResting(progressKey(profileID: profile.profileID)) else { continue }
            if isCancelled() { outcome.cancelled = true; break }
            let rows = try store.hermesRowsWithoutProject(installationID: installationID, profileID: profile.profileID,
                                                          after: state.afterFactID, limit: remaining)
            var moves: [(Int64, String)] = []
            var left: [Reason: Int] = [:]
            if !rows.isEmpty {
                guard let lookup = SessionLookup(databasePath: profile.databasePath) else {
                    resting.rest(progressKey(profileID: profile.profileID))
                    NSLog("Usage project repair (Hermes, one profile): database unavailable, %d rows waiting; retried in %d hours or at the next start",
                          rows.count, Int(unavailableRetry / 3600))
                    continue
                }
                var answers: [String: Result<String, Reason>] = [:]
                var cancelled = false
                for (index, row) in rows.enumerated() {
                    if index % 64 == 63, isCancelled() { cancelled = true; outcome.rowsChecked += index; break }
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
            if isCancelled() { outcome.cancelled = true; outcome.rowsChecked += rows.count; break }
            var moved = 0
            let locked = Date()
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
            outcome.lockSeconds += Date().timeIntervalSince(locked)
            remaining -= rows.count
            outcome.rowsChecked += rows.count
            outcome.rowsMoved += moved
            if finished { outcome.profilesFinished += 1 }
            if !rows.isEmpty || finished {
                NSLog("Usage project repair (Hermes, one profile): %@", UsageProjectRepairLog.line(
                    round: moved, left: Dictionary(uniqueKeysWithValues: left.map { ($0.key.rawValue, $0.value) }),
                    sessions: Set(rows.compactMap(\.session)).count, bytes: 0,
                    totals: finished ? (state.rowsMoved, state.rowsLeft, nil) : nil))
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
            // #200: when the session started, to date its folder's repository.
            let started = columns.contains("started_at") ? "started_at" : "NULL"
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT cwd, \(root), \(started) FROM sessions WHERE id = ?;", -1, &prepared, nil) == SQLITE_OK,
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
            let started = HermesLedgerSourceReader.milliseconds(fromEpochSeconds: HermesLedgerSourceReader.double(statement, 2))
            // #195: a fill of saved usage: the disk now (or visualizer's saved
            // record of that folder), never a cached answer; else Hermes's own
            // `git_repo_root`, by its folder name when it is not on disk.
            // #200: either only when it shows the repository at the session's start.
            let answer = resolver.durableAnswer(forWorkingDirectory: cwd, seenAt: started)
            if case .repository(let project) = answer { return .success(project) }
            if let project = resolver.durableProjectID(forRecordedRepositoryRoot: root, seenAt: started) {
                return .success(project)
            }
            if answer == .newer { return .failure(.worktreeNewer) }
            if answer == .unproven { return .failure(.worktreeUnproven) }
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
        try withStatement(UsageProjectRepairSQL.hermesRows) { statement in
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
        try withStatement(UsageProjectRepairSQL.hermesFill) { statement in
            try bind(statement, 1, project)
            try bindInt64(statement, 2, factID)
            try stepToCompletion(statement)
            return Int(sqlite3_changes(sqlite3_db_handle(statement)))
        }
    }
}
