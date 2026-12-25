@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
import VisualizerTestSupport
import XCTest

/// #200: visualizer knows which repository a folder belongs to, and (since
/// #200) since when. A plain worktree folder can be one repository's when a
/// session runs there and another's later: a permanent move of saved usage
/// by a linked worktree now needs the folder to have become that
/// repository's worktree no later than the session's first line there.
/// Git writes the worktree's `.git` file and its `commondir` and `gitdir` at
/// `git worktree add`; a move, a repair or a copy writes a newer time or
/// breaks the way back, which only ever leaves the row. A saved record says
/// nothing after a walk last found it. A folder in its repository's own
/// checkout is named by its path, unless another repository was seen there.
///
/// Real Git repositories and worktrees, in this test's own folder under
/// `/var/tmp`; Git's files are dated as if each step happened hours ago.
final class LinuxFolderRecordTime200Tests: XCTestCase {
    private var work: URL!
    private var home: URL!
    private let installation = "linux-200-install"
    private let day = "2026-12-01"
    /// The fixtures' clock: Git's files and session lines are set before it.
    private let base = Date()

    override func setUpWithError() throws {
        work = URL(fileURLWithPath: "/var/tmp/visualizer-200-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        home = work.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        sharedT3 = UsageProjectResolver.shared.t3Worktrees
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: home)
    }

    private var sharedT3: T3WorktreeProjects!

    override func tearDown() {
        if let sharedT3 { UsageProjectResolver.shared.t3Worktrees = sharedT3 }
        if let work { try? FileManager.default.removeItem(at: work) }
        work = nil
    }

    // MARK: Git

    @discardableResult
    private func run(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                               "HOME": home.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: arguments.prefix(2).joined(separator: " "), code: Int(process.terminationStatus))
        }
        return String(decoding: data, as: UTF8.self)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        try run(["git", "-c", "user.name=visualizer-tests", "-c", "user.email=tests@example.invalid",
                 "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"] + arguments, in: directory)
    }

    private func repository(_ name: String, at parent: URL? = nil) throws -> URL {
        let repo = (parent ?? work).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], in: repo)
        try git(["commit", "-q", "--allow-empty", "-m", "fixture"], in: repo)
        return repo
    }

    /// `git worktree add`, dated as if run at `addedAt`.
    private func addWorktree(of repo: URL, at folder: URL, addedAt: Date?) throws {
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try git(["worktree", "add", "-q", "-b", "b-\(UUID().uuidString.prefix(8))", folder.path], in: repo)
        if let addedAt { try date(folder, at: addedAt) }
    }

    /// Dates the files `git worktree add` writes for `folder`.
    private func date(_ folder: URL, at time: Date) throws {
        let admin = try adminFolder(of: folder)
        for file in [folder.appendingPathComponent(".git"), admin.appendingPathComponent("commondir"),
                     admin.appendingPathComponent("gitdir")] {
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
        }
    }

    private func adminFolder(of folder: URL) throws -> URL {
        let text = try String(contentsOf: folder.appendingPathComponent(".git"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(text.hasPrefix("gitdir: /"), text)
        return URL(fileURLWithPath: String(text.dropFirst("gitdir: ".count)))
    }

    private func removeWorktree(_ folder: URL, of repo: URL) throws {
        try git(["worktree", "remove", "--force", folder.path], in: repo)
    }

    private func ago(_ hours: Double) -> Date { base.addingTimeInterval(-hours * 3600) }

    private func resolver() -> UsageProjectResolver {
        UsageProjectResolver(homeDirectory: home, terminalHomes: [], temporaryRoots: [], skippedRoots: [],
                             t3Worktrees: T3WorktreeProjects(home: home))
    }

    private func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    // MARK: Transcripts and rows

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func claude(_ folder: URL, at time: Date?, id: String = UUID().uuidString) -> String {
        var object: [String: Any] = [
            "type": "assistant", "cwd": folder.path, "requestId": "req-\(id)",
            "message": ["id": "msg-\(id)", "model": "claude-sonnet-4-5", "usage": ["input_tokens": 10, "output_tokens": 5]],
        ]
        if let time { object["timestamp"] = Self.iso.string(from: time) }
        return json(object)
    }

    private func codex(_ folder: URL, at time: Date) -> [String] {
        let stamp = Self.iso.string(from: time)
        return [
            json(["timestamp": stamp, "type": "session_meta", "payload": ["cwd": folder.path, "timestamp": stamp]]),
            json(["timestamp": stamp, "type": "turn_context", "payload": ["cwd": folder.path, "model": "gpt-5.4"]]),
            json(["timestamp": stamp, "type": "event_msg", "payload": [
                "type": "token_count", "info": ["total_token_usage": ["input_tokens": 10, "output_tokens": 1, "total_tokens": 11]],
            ]]),
        ]
    }

    private struct Row {
        let label: String
        let lines: [String]
        var codex = false
        let session = UUID().uuidString.lowercased()
    }

    private struct Outcome {
        let store: UsageLedgerStore
        let path: String
        var left: [String: Int]
        func project(_ row: Row) -> String? {
            try? store.withStatement("SELECT project_id FROM usage_fact WHERE child_session_id = ?;") { statement in
                try store.bind(statement, 1, row.session)
                return try store.stepRow(statement) ? store.columnText(statement, 0) : nil
            }
        }
    }

    /// Day rows an old build recorded under each row's folder name, with
    /// their transcripts, repaired (the transcript walk) by `resolver`.
    private func repair(_ rows: [Row], resolver: UsageProjectResolver) throws -> Outcome {
        let root = work.appendingPathComponent("ledger-\(UUID().uuidString)", isDirectory: true)
        let claudeRoot = root.appendingPathComponent("claude/projects/-project", isDirectory: true)
        let codexRoot = root.appendingPathComponent("codex/sessions", isDirectory: true)
        let codexDay = codexRoot.appendingPathComponent("2026/12/01", isDirectory: true)
        for folder in [claudeRoot, codexDay] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let path = root.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: path)
        _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-200", createdAtMs: 1)
        let dayStart = Int64(try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)).timeIntervalSince1970 * 1000)
        _ = try store.apply(facts: rows.map { row in
            UsageLedgerFact(installationID: installation, measurementSource: (row.codex ? CLILedgerLane.codexCLI : .claudeCode).measurementSource,
                            sourceEventID: "e-\(row.session)", sourceRevision: 0, harness: row.codex ? .codexCLI : .claudeCode,
                            profileID: nil, projectID: row.label, childSessionID: row.session, provider: row.codex ? "openai" : "anthropic",
                            model: row.codex ? "gpt-5.4" : "claude-sonnet-4-5", billingClass: .meteredAPI, quality: .exactSourceRecorded,
                            periodGrain: .day, dayKey: day, counts: UsageLedgerCounts(totalTokens: 15, inputTokens: 10, outputTokens: 5),
                            sourceAtMs: dayStart, observedAtMs: dayStart)
        })
        for row in rows {
            let file = row.codex ? codexDay.appendingPathComponent("rollout-2026-12-01T10-00-00-\(row.session).jsonl")
                : claudeRoot.appendingPathComponent("\(row.session).jsonl")
            try Data((row.lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        }
        let files = CLILedgerDiscovery.claudeFiles(projectsRoot: root.appendingPathComponent("claude/projects"))
            + CLILedgerDiscovery.codexFiles(sessionsRoot: codexRoot)
        XCTAssertEqual(files.count, rows.count)
        _ = try CLILedgerProjectRepair.run(store: store, files: files, installationID: installation, resolver: resolver)
        let state = try CLILedgerProjectRepair.loadState(store)
        XCTAssertTrue(state.done)
        addTeardownBlock { store.close() }
        return Outcome(store: store, path: path, left: state.totals.rowsLeft)
    }

    /// A walk's records, as a ledger saved them and the next start restores them.
    private func restarted(from records: [String: UsageProjectResolver.RepositoryIdentity]) -> UsageProjectResolver {
        let resolver = resolver()
        resolver.restoreRecordedRepositories(records)
        return resolver
    }

    // MARK: A folder another repository used later

    /// Live: the folder is B's worktree now, since after the first session.
    func testAFolderReusedByAnotherRepositoryKeepsTheOlderUsage() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-1", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        try removeWorktree(folder, of: a)
        try addWorktree(of: b, at: folder, addedAt: ago(24))
        let inA = Row(label: "fix-1", lines: [claude(folder, at: ago(48))])
        let inB = Row(label: "fix-1", lines: [claude(folder, at: ago(12))])
        let spans = Row(label: "fix-1", lines: [claude(folder, at: ago(48)), claude(folder, at: ago(12))])
        let codexInA = Row(label: "fix-1", lines: codex(folder, at: ago(48)), codex: true)
        let outcome = try repair([inA, inB, spans, codexInA], resolver: resolver())
        XCTAssertEqual(outcome.project(inA), "fix-1", "A's session is not B's")
        XCTAssertEqual(outcome.project(spans), "fix-1", "a session that spans the change")
        XCTAssertEqual(outcome.project(codexInA), "fix-1", "Codex's session_meta is dated too")
        XCTAssertEqual(outcome.project(inB), "b-repo")
        XCTAssertEqual(outcome.left["worktreeNewer"], 3)
    }

    /// Gone, with the record a walk made while B's worktree was there.
    func testAGoneFolderWithARecordMadeAfterTheReuse() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-2", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        try removeWorktree(folder, of: a)
        try addWorktree(of: b, at: folder, addedAt: ago(24))
        let walked = resolver()
        XCTAssertEqual(walked.projectID(forWorkingDirectory: folder.path), "b-repo")
        try removeWorktree(folder, of: b)
        let inA = Row(label: "fix-2", lines: [claude(folder, at: ago(48))])
        let inB = Row(label: "fix-2", lines: [claude(folder, at: ago(12))])
        let outcome = try repair([inA, inB], resolver: restarted(from: walked.recordedRepositories))
        XCTAssertEqual(outcome.project(inA), "fix-2")
        XCTAssertEqual(outcome.project(inB), "b-repo", "B's record shows B's own session")
        XCTAssertEqual(outcome.left["worktreeNewer"], 1)
    }

    /// Gone, with only the record a walk made while A's worktree was there:
    /// it says nothing after that walk.
    func testAGoneFolderWithARecordMadeBeforeTheReuse() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-3", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        let walked = resolver()
        XCTAssertEqual(walked.projectID(forWorkingDirectory: folder.path), "a-repo")
        // Saved by a walk at that time.
        let records = walked.recordedRepositories.mapValues { seen($0, at: ago(60)) }
        try removeWorktree(folder, of: a)
        try addWorktree(of: b, at: folder, addedAt: ago(24))
        try removeWorktree(folder, of: b)
        let inA = Row(label: "fix-3", lines: [claude(folder, at: ago(66))])
        let inB = Row(label: "fix-3", lines: [claude(folder, at: ago(12))])
        let outcome = try repair([inA, inB], resolver: restarted(from: records))
        XCTAssertEqual(outcome.project(inA), "a-repo", "seen there by A's walk")
        XCTAssertEqual(outcome.project(inB), "fix-3", "after A's walk the record says nothing")
        XCTAssertEqual(outcome.left["worktreeUnproven"], 1)
    }

    private func seen(_ identity: UsageProjectResolver.RepositoryIdentity, at time: Date) -> UsageProjectResolver.RepositoryIdentity {
        UsageProjectResolver.RepositoryIdentity(commonDirectoryID: identity.commonDirectoryID, name: identity.name,
                                                ownMarker: identity.ownMarker, ownCheckout: identity.ownCheckout,
                                                linkedSinceMs: identity.linkedSinceMs, seenMs: ms(time), reused: identity.reused,
                                                scratch: identity.scratch)
    }

    /// A worktree added and used on the same day moves, Claude Code and Codex.
    func testAWorktreeUsedOnTheDayItWasAddedMoves() throws {
        let a = try repository("a-repo")
        let folder = work.appendingPathComponent("worktrees/fix-4", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: nil)
        let now = Date().addingTimeInterval(1)
        let session = Row(label: "fix-4", lines: [claude(folder, at: now)])
        let codexSession = Row(label: "fix-4", lines: codex(folder, at: now), codex: true)
        let outcome = try repair([session, codexSession], resolver: resolver())
        XCTAssertEqual(outcome.project(session), "a-repo")
        XCTAssertEqual(outcome.project(codexSession), "a-repo")
    }

    /// A record an earlier build saved has no times: on its own it moves nothing.
    func testAnOldRecordWithoutATimeMovesNothing() throws {
        let a = try repository("a-repo")
        let folder = work.appendingPathComponent("worktrees/fix-5", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        let walked = resolver()
        XCTAssertEqual(walked.projectID(forWorkingDirectory: folder.path), "a-repo")
        let old = walked.recordedRepositories.mapValues {
            UsageProjectResolver.RepositoryIdentity(commonDirectoryID: $0.commonDirectoryID, name: $0.name)
        }
        try removeWorktree(folder, of: a)
        let session = Row(label: "fix-5", lines: [claude(folder, at: ago(1))])
        let outcome = try repair([session], resolver: restarted(from: old))
        XCTAssertEqual(outcome.project(session), "fix-5")
        XCTAssertEqual(outcome.left["worktreeUnproven"], 1)
    }

    // MARK: Worktrees whose files do not date them

    /// `git worktree move` keeps the old `.git` and `commondir` times; Git's
    /// `gitdir` for it is written anew.
    func testAMovedWorktreeNeverMovesOlderUsage() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-6", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(96))
        try removeWorktree(folder, of: a)
        let elsewhere = work.appendingPathComponent("elsewhere/fix-6", isDirectory: true)
        try addWorktree(of: b, at: elsewhere, addedAt: ago(72))
        try git(["worktree", "move", elsewhere.path, folder.path], in: b)
        let inA = Row(label: "fix-6", lines: [claude(folder, at: ago(48))])
        let inB = Row(label: "fix-6", lines: [claude(folder, at: Date().addingTimeInterval(1))])
        let outcome = try repair([inA, inB], resolver: resolver())
        XCTAssertEqual(outcome.project(inA), "fix-6")
        XCTAssertEqual(outcome.project(inB), "b-repo", "used after the move")
    }

    /// A worktree moved by hand and repaired with `git worktree repair`.
    func testARepairedWorktreeNeverMovesOlderUsage() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-7", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(96))
        try removeWorktree(folder, of: a)
        let elsewhere = work.appendingPathComponent("elsewhere/fix-7", isDirectory: true)
        try addWorktree(of: b, at: elsewhere, addedAt: ago(72))
        try FileManager.default.moveItem(at: elsewhere, to: folder)
        try git(["worktree", "repair"], in: folder)
        let inA = Row(label: "fix-7", lines: [claude(folder, at: ago(48))])
        let outcome = try repair([inA], resolver: resolver())
        XCTAssertEqual(outcome.project(inA), "fix-7")
        XCTAssertEqual(outcome.left["worktreeNewer"], 1)
    }

    /// A copy that kept its times: Git's `gitdir` for it names the original.
    func testACopiedWorktreeNeverMovesUsage() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-8", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(96))
        try removeWorktree(folder, of: a)
        let elsewhere = work.appendingPathComponent("elsewhere/fix-8", isDirectory: true)
        try addWorktree(of: b, at: elsewhere, addedAt: ago(72))
        try run(["cp", "-a", elsewhere.path, folder.path], in: work)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(".git").path)[.modificationDate] as? Date,
                       try FileManager.default.attributesOfItem(atPath: elsewhere.appendingPathComponent(".git").path)[.modificationDate] as? Date)
        let inA = Row(label: "fix-8", lines: [claude(folder, at: ago(48))])
        let later = Row(label: "fix-8", lines: [claude(folder, at: ago(1))])
        let outcome = try repair([inA, later], resolver: resolver())
        XCTAssertEqual(outcome.project(inA), "fix-8")
        XCTAssertEqual(outcome.project(later), "fix-8", "nothing dates a copy")
        XCTAssertEqual(outcome.left["worktreeUnproven"], 2)
    }

    // MARK: Times that are not known

    /// Lines with no time show nothing for a linked worktree; a folder in
    /// its repository's own checkout is named by its path.
    func testATranscriptWithNoTimestamps() throws {
        let a = try repository("a-repo")
        let folder = work.appendingPathComponent("worktrees/fix-9", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        let plain = try repository("plain-repo")
        let subfolder = plain.appendingPathComponent("tools", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let linked = Row(label: "fix-9", lines: [claude(folder, at: nil), claude(folder, at: ago(1))])
        let checkout = Row(label: "tools", lines: [claude(subfolder, at: nil)])
        let outcome = try repair([linked, checkout], resolver: resolver())
        XCTAssertEqual(outcome.project(linked), "fix-9", "its first line has no time")
        XCTAssertEqual(outcome.project(checkout), "plain-repo")
        XCTAssertEqual(outcome.left["worktreeUnproven"], 1)
    }

    /// A path a walk found in two repositories: a plain folder in a
    /// checkout that was another repository's worktree before.
    func testAPathSeenInTwoRepositoriesNamesNeither() throws {
        let a = try repository("a-repo"), outer = try repository("outer-repo")
        let folder = outer.appendingPathComponent("scratch", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        let walked = resolver()
        XCTAssertEqual(walked.projectID(forWorkingDirectory: folder.path), "a-repo")
        try removeWorktree(folder, of: a)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let later = restarted(from: walked.recordedRepositories)
        let session = Row(label: "scratch", lines: [claude(folder, at: ago(1))])
        let outcome = try repair([session], resolver: later)
        XCTAssertEqual(outcome.project(session), "scratch")
        XCTAssertEqual(outcome.left["worktreeUnproven"], 1)
        let key = try XCTUnwrap(later.recordedRepositories.first { $0.value.name == "outer-repo" && $0.value.reused == true }?.key)
        // A restore of the older record, as the next ledger open does, keeps it.
        later.restoreRecordedRepositories(walked.recordedRepositories)
        XCTAssertEqual(later.recordedRepositories[key]?.reused, true)
        XCTAssertEqual(later.recordedRepositories[key]?.name, "outer-repo")
    }

    // MARK: #185: worktrees of a Git-tracked home from Git's list

    func testHomeWorktreesFromGitsListCarryTheirTimes() throws {
        try git(["init", "-q"], in: home)
        try git(["commit", "-q", "--allow-empty", "-m", "fixture"], in: home)
        let kept = work.appendingPathComponent("worktrees/dot-feature", isDirectory: true)
        let lost = work.appendingPathComponent("worktrees/dot-lost", isDirectory: true)
        try addWorktree(of: home, at: kept, addedAt: ago(48))
        try addWorktree(of: home, at: lost, addedAt: ago(48))
        try FileManager.default.removeItem(at: lost)
        let notes = home.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        // A release before #185 recorded home's repository for home and a plain folder.
        func key(_ url: URL) -> String { ReadOnlyPseudonym.make("git-path", raw: url.standardizedFileURL.resolvingSymlinksInPath().path) }
        let identity = UsageProjectResolver.RepositoryIdentity(
            commonDirectoryID: ReadOnlyPseudonym.make("git-common", raw: home.appendingPathComponent(".git").resolvingSymlinksInPath().path),
            name: home.lastPathComponent)
        let listed = restarted(from: [key(home): identity, key(notes): identity])
        XCTAssertNotNil(listed.recordedRepositories[key(kept)]?.linkedSinceMs, "dated by its own files")
        XCTAssertNotNil(listed.recordedRepositories[key(lost)], "listed by Git")
        XCTAssertNil(listed.recordedRepositories[key(lost)]?.linkedSinceMs, "no `.git` file left to date it")
        try FileManager.default.removeItem(at: kept)
        let before = Row(label: "dot-feature", lines: [claude(kept, at: ago(72))])
        let after = Row(label: "dot-feature", lines: [claude(kept, at: ago(24))])
        let undated = Row(label: "dot-lost", lines: [claude(lost, at: ago(24))])
        let outcome = try repair([before, after, undated], resolver: listed)
        XCTAssertEqual(outcome.project(before), "dot-feature")
        XCTAssertEqual(outcome.project(after), home.lastPathComponent)
        XCTAssertEqual(outcome.project(undated), "dot-lost")
        XCTAssertEqual(outcome.left["worktreeNewer"], 1)
        XCTAssertEqual(outcome.left["worktreeUnproven"], 1)
    }

    // MARK: Hermes

    func testHermesSessionsAreDatedByTheirStart() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-10", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        try removeWorktree(folder, of: a)
        try addWorktree(of: b, at: folder, addedAt: ago(24))
        let state = work.appendingPathComponent("state.db").path
        let db = try UsageLedgerStore(path: work.appendingPathComponent("hermes-ledger.db").path)
        defer { db.close() }
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(state, &handle), SQLITE_OK)
        sqlite3_exec(handle, "CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, started_at REAL);"
            + "INSERT INTO sessions VALUES ('h-old', '\(folder.path)', \(ago(48).timeIntervalSince1970)),"
            + "('h-new', '\(folder.path)', \(ago(12).timeIntervalSince1970));", nil, nil, nil)
        sqlite3_close(handle)
        _ = try db.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-200", createdAtMs: 1)
        let dayStart = Int64(try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)).timeIntervalSince1970 * 1000)
        _ = try db.apply(facts: ["h-old", "h-new"].map { session in
            UsageLedgerFact(installationID: installation, measurementSource: "hermes.session_model_usage.v1",
                            sourceEventID: "h-\(session)", sourceRevision: 0, harness: .hermes, profileID: "builder",
                            projectID: nil, childSessionID: session, provider: "anthropic", model: "claude-sonnet-4-5",
                            billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                            counts: UsageLedgerCounts(totalTokens: 10, inputTokens: 5, outputTokens: 5),
                            sourceAtMs: dayStart, observedAtMs: dayStart)
        })
        let outcome = try HermesProjectRepair.run(store: db, profiles: [("builder", state)], installationID: installation,
                                                  resolver: resolver())
        XCTAssertEqual(outcome.rowsMoved, 1)
        func project(_ session: String) throws -> String? {
            try db.withStatement("SELECT project_id FROM usage_fact WHERE child_session_id = ?;") { statement in
                try db.bind(statement, 1, session)
                return try db.stepRow(statement) ? db.columnText(statement, 0) : nil
            }
        }
        XCTAssertNil(try project("h-old"))
        XCTAssertEqual(try project("h-new"), "b-repo")
        XCTAssertEqual(try HermesProjectRepair.loadState(db, profileID: "builder").rowsLeft, ["worktreeNewer": 1])
    }

    // MARK: Live reading of an old transcript (#200, point 6)

    /// A transcript read late (a new install, say) is dated by its lines:
    /// its folder's later repository is not its project.
    func testAnOldTranscriptReadLateKeepsItsFolderName() throws {
        let a = try repository("a-repo"), b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-11", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        try removeWorktree(folder, of: a)
        try addWorktree(of: b, at: folder, addedAt: ago(24))
        let root = work.appendingPathComponent("live", isDirectory: true)
        let claudeRoot = root.appendingPathComponent("claude/projects", isDirectory: true)
        let codexRoot = root.appendingPathComponent("codex/sessions", isDirectory: true)
        let codexDay = codexRoot.appendingPathComponent("2026/12/01", isDirectory: true)
        for folder in [claudeRoot.appendingPathComponent("-project"), codexDay] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let old = Row(label: "fix-11", lines: [claude(folder, at: ago(48))])
        let new = Row(label: "fix-11", lines: [claude(folder, at: ago(12))])
        let codexOld = Row(label: "fix-11", lines: codex(folder, at: ago(48)), codex: true)
        for row in [old, new] {
            try Data((row.lines.joined(separator: "\n") + "\n").utf8)
                .write(to: claudeRoot.appendingPathComponent("-project/\(row.session).jsonl"))
        }
        try Data((codexOld.lines.joined(separator: "\n") + "\n").utf8)
            .write(to: codexDay.appendingPathComponent("rollout-2026-12-01T10-00-00-\(codexOld.session).jsonl"))
        let path = root.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-200", createdAtMs: 1)
        var configuration = CLILedgerImporter.Configuration(claudeProjectsRoot: claudeRoot, codexSessionsRoot: codexRoot,
                                                            installationID: installation)
        configuration.projectRepairByteBudget = 0
        _ = CLILedgerImporter(configuration: configuration).runRound(store: store, nowMs: ms(base))
        func projects(_ row: Row) throws -> [String] {
            try store.withStatement("SELECT DISTINCT project_id FROM usage_fact WHERE child_session_id = ?;") { statement in
                try store.bind(statement, 1, row.session)
                var values: [String] = []
                while try store.stepRow(statement) { if let value = store.columnText(statement, 0) { values.append(value) } }
                return values
            }
        }
        XCTAssertEqual(try projects(old), ["fix-11"])
        XCTAssertEqual(try projects(codexOld), ["fix-11"])
        XCTAssertEqual(try projects(new), ["b-repo"])
    }

    // MARK: New usage of a removed worktree after a restart

    /// A ledger whose saved records are `records`, as a release that walked
    /// the folders left them.
    private func ledger(_ name: String, records: [String: UsageProjectResolver.RepositoryIdentity]) throws -> (root: URL, path: String) {
        let root = work.appendingPathComponent(name, isDirectory: true)
        for folder in [root.appendingPathComponent("claude/projects/-project"), root.appendingPathComponent("codex/sessions/2026/12/01")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let path = root.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-200", createdAtMs: 1)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for (key, identity) in records {
            try store.writeMetadata(key: "git_resolution." + key, value: String(decoding: try encoder.encode(identity), as: UTF8.self))
        }
        return (root, path)
    }

    /// One importer round over `root`'s transcripts; the ledger's records
    /// are restored as it opens.
    private func ingest(_ root: URL, _ path: String) throws {
        let store = try UsageLedgerStore(path: path)
        defer { store.close() }
        var configuration = CLILedgerImporter.Configuration(claudeProjectsRoot: root.appendingPathComponent("claude/projects"),
                                                            codexSessionsRoot: root.appendingPathComponent("codex/sessions"),
                                                            installationID: installation)
        configuration.projectRepairByteBudget = 0
        _ = CLILedgerImporter(configuration: configuration).runRound(store: store, nowMs: ms(base))
    }

    private func write(_ lines: [String], session: String, under root: URL, codex: Bool = false, appending: Bool = false) throws {
        let file = codex ? root.appendingPathComponent("codex/sessions/2026/12/01/rollout-2026-12-01T10-00-00-\(session).jsonl")
            : root.appendingPathComponent("claude/projects/-project/\(session).jsonl")
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        if appending, let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: file)
        }
    }

    private func projects(_ session: String, in path: String) throws -> [String] {
        let store = try UsageLedgerStore(path: path)
        defer { store.close() }
        return try store.withStatement("SELECT DISTINCT project_id FROM usage_fact WHERE child_session_id = ? ORDER BY project_id;") { statement in
            try store.bind(statement, 1, session)
            var values: [String] = []
            while try store.stepRow(statement) { values.append(store.columnText(statement, 0) ?? "") }
            return values
        }
    }

    /// The records a walk of `folder` makes, last walked at `seen`.
    private func records(of folder: URL, seen time: Date, reused: Bool = false) -> [String: UsageProjectResolver.RepositoryIdentity] {
        let walker = resolver()
        XCTAssertNotNil(walker.projectID(forWorkingDirectory: folder.path))
        return walker.recordedRepositories.mapValues { identity in
            let dated = seen(identity, at: time)
            return reused ? UsageProjectResolver.RepositoryIdentity(commonDirectoryID: dated.commonDirectoryID, name: dated.name,
                                                                     ownMarker: dated.ownMarker, ownCheckout: dated.ownCheckout,
                                                                     linkedSinceMs: dated.linkedSinceMs, seenMs: dated.seenMs, reused: true) : dated
        }
    }

    /// A worktree used for days, its record last saved two days ago, then
    /// removed. After a restart, the session's unread last lines keep its
    /// repository: one session, one name. A rewrite of saved usage still
    /// stops at the last walk.
    func testARemovedWorktreeKeepsItsRepositoryForLinesReadAfterARestart() throws {
        let b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-12", isDirectory: true)
        try addWorktree(of: b, at: folder, addedAt: ago(120))
        let saved = records(of: folder, seen: ago(48))
        try removeWorktree(folder, of: b)
        let (root, path) = try ledger("restart", records: saved)
        let session = UUID().uuidString.lowercased(), codexSession = UUID().uuidString.lowercased()
        try write([claude(folder, at: ago(96)), claude(folder, at: ago(72))], session: session, under: root)
        try write(codex(folder, at: ago(96)), session: codexSession, under: root, codex: true)
        try ingest(root, path)
        XCTAssertEqual(try projects(session, in: path), ["b-repo"])
        // The restart: what was not read yet, after the last saved walk.
        try write([claude(folder, at: ago(12)), claude(folder, at: ago(2))], session: session, under: root, appending: true)
        try ingest(root, path)
        XCTAssertEqual(try projects(session, in: path), ["b-repo"], "the later lines keep the session's repository")
        XCTAssertEqual(try projects(codexSession, in: path), ["b-repo"])
        // The permanent rewrite is strict: nothing shows the folder after its last walk.
        let shared = UsageProjectResolver.shared
        XCTAssertEqual(shared.durableAnswer(forWorkingDirectory: folder.path, seenAt: ms(ago(72))), .repository("b-repo"))
        XCTAssertEqual(shared.durableAnswer(forWorkingDirectory: folder.path, seenAt: ms(ago(12))), .unproven)
    }

    /// The same transcript read again in full into a fresh ledger (a rebuild).
    func testAFullReReadOfARemovedWorktreeKeepsOneName() throws {
        let b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-13", isDirectory: true)
        try addWorktree(of: b, at: folder, addedAt: ago(120))
        let saved = records(of: folder, seen: ago(48))
        try removeWorktree(folder, of: b)
        let (root, path) = try ledger("reread", records: saved)
        let session = UUID().uuidString.lowercased()
        try write([claude(folder, at: ago(96)), claude(folder, at: ago(12)), claude(folder, at: nil)], session: session, under: root)
        try ingest(root, path)
        XCTAssertEqual(try projects(session, in: path), ["b-repo"])
    }

    /// A removed folder whose path was seen in two repositories: only what
    /// the record shows (its worktree's time up to its last walk) gets the
    /// repository; later lines keep the folder's name.
    func testAReusedPathAfterARestartKeepsTheFolderNameForLaterLines() throws {
        let b = try repository("b-repo")
        let folder = work.appendingPathComponent("worktrees/fix-14", isDirectory: true)
        try addWorktree(of: b, at: folder, addedAt: ago(120))
        let saved = records(of: folder, seen: ago(48), reused: true)
        try removeWorktree(folder, of: b)
        let (root, path) = try ledger("reused", records: saved)
        let shown = UUID().uuidString.lowercased(), later = UUID().uuidString.lowercased()
        try write([claude(folder, at: ago(96))], session: shown, under: root)
        try write([claude(folder, at: ago(12))], session: later, under: root)
        try ingest(root, path)
        XCTAssertEqual(try projects(shown, in: path), ["b-repo"])
        XCTAssertEqual(try projects(later, in: path), ["fix-14"])
    }

    // MARK: Times are not news

    /// Two walks of the same folder: the report fingerprint is the same, and
    /// the ledger is not written for the time alone; a round that writes
    /// usage anyway saves a last walk a day later; a round with nothing new
    /// writes nothing.
    func testAWalksTimeAloneChangesNoReportAndWritesNothing() throws {
        let b = try repository("times-repo")
        let folder = work.appendingPathComponent("worktrees/fix-15", isDirectory: true)
        try addWorktree(of: b, at: folder, addedAt: ago(120))
        let isolated = IsolatedDefaults("folder-record-time-200")
        defer { isolated.remove() }
        let defaults = isolated.defaults
        let shared = UsageProjectResolver.shared
        XCTAssertEqual(shared.durableAnswer(forWorkingDirectory: folder.path, seenAt: ms(ago(1))), .repository("times-repo"))
        let key = try XCTUnwrap(shared.recordedRepositories.first { $0.value.name == "times-repo" && $0.value.linkedSinceMs != nil }?.key)
        let path = work.appendingPathComponent("times.db").path
        let first = try UsageLedgerStore(path: path)
        _ = try first.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-200", createdAtMs: 1)
        _ = try first.inTransaction { try first.applyFactsInOpenTransaction([]) }
        first.close()
        let savedValue = try metadata(key, in: path)
        let before = try UsageReportLedgerSource.publicationSettings(defaults: defaults)
        let firstSeen = try XCTUnwrap(shared.recordedRepositories[key]?.seenMs)
        usleep(5_000)
        XCTAssertEqual(shared.durableAnswer(forWorkingDirectory: folder.path, seenAt: ms(ago(1))), .repository("times-repo"))
        XCTAssertGreaterThan(try XCTUnwrap(shared.recordedRepositories[key]?.seenMs), firstSeen, "the second walk moved the time")
        XCTAssertEqual(try UsageReportLedgerSource.publicationSettings(defaults: defaults), before)
        // Reopened, with and without usage to write: the time alone stays unsaved.
        XCTAssertEqual(try round(path, facts: []), false, "a round with nothing new writes nothing")
        XCTAssertEqual(try round(path, facts: [fact()]), true)
        XCTAssertEqual(try metadata(key, in: path), savedValue, "a time less than a day later is not saved")
        // The ledger's record a day older: a round that writes usage saves the new time; one with nothing new does not.
        let stale = seen(try XCTUnwrap(shared.recordedRepositories[key]), at: ago(30))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let store = try UsageLedgerStore(path: path)
        try store.writeMetadata(key: "git_resolution." + key, value: String(decoding: try encoder.encode(stale), as: UTF8.self))
        store.close()
        XCTAssertEqual(try round(path, facts: []), false)
        XCTAssertEqual(try JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(try metadata(key, in: path).utf8)).seenMs,
                       stale.seenMs)
        XCTAssertEqual(try round(path, facts: [fact()]), true)
        let refreshed = try JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(try metadata(key, in: path).utf8))
        XCTAssertEqual(refreshed.seenMs, shared.recordedRepositories[key]?.seenMs)
        XCTAssertEqual(try UsageReportLedgerSource.publicationSettings(defaults: defaults), before)
    }

    private func metadata(_ key: String, in path: String) throws -> String {
        let store = try UsageLedgerStore(path: path)
        defer { store.close() }
        return try XCTUnwrap(try store.metadataValue(forKey: "git_resolution." + key))
    }

    private var facts = 0

    private func fact() -> UsageLedgerFact {
        facts += 1
        let dayStart = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        return UsageLedgerFact(installationID: installation, measurementSource: CLILedgerLane.claudeCode.measurementSource,
                               sourceEventID: "times-\(facts)", sourceRevision: 0, harness: .claudeCode, profileID: nil,
                               projectID: "times-repo", childSessionID: "times", provider: "anthropic", model: "claude-sonnet-4-5",
                               billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                               counts: UsageLedgerCounts(totalTokens: 15, inputTokens: 10, outputTokens: 5),
                               sourceAtMs: dayStart, observedAtMs: dayStart)
    }

    /// Opens the ledger and applies `facts` as an ingest round does; whether
    /// anything was committed after the open (SQLite's `data_version`, seen
    /// from another connection).
    private func round(_ path: String, facts: [UsageLedgerFact]) throws -> Bool {
        let store = try UsageLedgerStore(path: path)
        var watcher: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &watcher, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(watcher) }
        func version() -> Int64 {
            var statement: OpaquePointer?
            sqlite3_prepare_v2(watcher, "PRAGMA data_version;", -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int64(statement, 0) : -1
        }
        let before = version()
        if facts.isEmpty {
            _ = try store.inTransaction { try store.applyFactsInOpenTransaction([]) }
        } else {
            _ = try store.apply(facts: facts)
        }
        let after = version()
        store.close()
        return after != before
    }

    // MARK: The saved form

    /// A ledger this version wrote opens in the previous one: the new fields
    /// are left out of what it reads, and what it saves reads here as a
    /// record with no times.
    func testARecordThisVersionSavesReadsInThePreviousVersion() throws {
        struct Previous: Codable, Equatable {
            let commonDirectoryID: String
            let name: String
            let ownMarker: Bool?
        }
        let identity = UsageProjectResolver.RepositoryIdentity(commonDirectoryID: "git-common-1", name: "app", ownMarker: true,
                                                               ownCheckout: nil, linkedSinceMs: 1_800_000_000_000,
                                                               seenMs: 1_800_000_100_000, reused: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let saved = try encoder.encode(identity)
        XCTAssertEqual(try JSONDecoder().decode(Previous.self, from: saved),
                       Previous(commonDirectoryID: "git-common-1", name: "app", ownMarker: true))
        let back = try JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self,
                                            from: try encoder.encode(Previous(commonDirectoryID: "git-common-1", name: "app", ownMarker: nil)))
        XCTAssertNil(back.linkedSinceMs)
        XCTAssertNil(back.seenMs)
        XCTAssertFalse(back.shows(at: 1_800_000_050_000, saved: true))
    }

    /// A walk that changes a record is saved: the next ledger open keeps it.
    func testAChangedRecordIsSavedAndNotUndoneByTheNextOpen() throws {
        let a = try repository("a-repo"), outer = try repository("outer-repo")
        let folder = outer.appendingPathComponent("again", isDirectory: true)
        try addWorktree(of: a, at: folder, addedAt: ago(72))
        let path = work.appendingPathComponent("records.db").path
        let shared = UsageProjectResolver.shared
        XCTAssertEqual(shared.projectID(forWorkingDirectory: folder.path), "a-repo")
        let first = try UsageLedgerStore(path: path)
        _ = try first.inTransaction { try first.applyFactsInOpenTransaction([]) }
        first.close()
        try removeWorktree(folder, of: a)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(shared.durableAnswer(forWorkingDirectory: folder.path, seenAt: ms(ago(1))), .unproven)
        let key = try XCTUnwrap(shared.recordedRepositories.first { $0.value.name == "outer-repo" && $0.value.reused == true }?.key)
        let second = try UsageLedgerStore(path: path)
        _ = try second.inTransaction { try second.applyFactsInOpenTransaction([]) }
        second.close()
        XCTAssertEqual(shared.recordedRepositories[key]?.reused, true, "the open restored the older record")
        let third = try UsageLedgerStore(path: path)
        defer { third.close() }
        let value = try XCTUnwrap(try third.metadataValue(forKey: "git_resolution." + key))
        let saved = try JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(value.utf8))
        XCTAssertEqual(saved.name, "outer-repo")
        XCTAssertEqual(saved.reused, true)
    }
}
