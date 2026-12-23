@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
import XCTest

/// #168: on Linux, usage was split by worktree folder instead of grouped by
/// repository. `UsageProjectResolver` skipped every path under `/home` (the
/// macOS automounter shortcut applied on Linux too), so no working directory
/// in a home folder was ever walked to its repository, and the ledger fell
/// back to the folder's base name.
///
/// Repositories and working folders live in a folder of this test's own under
/// `/var/tmp`: outside any repository, and not a folder the ledger labels
/// `tmp` (`/tmp` is). A path "under /home" is `/home` followed by `/../var/tmp/…`:
/// lexically under `/home`, which is all the shortcut looked at. Nothing is
/// written to a home folder.
final class LinuxWorktreeProjectTests: XCTestCase {
    /// The ledger and the tools' transcript folders.
    private var root: URL!
    /// Repositories, worktrees and plain folders.
    private var work: URL!
    private let homeRoot = "/" + "home"

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
        work = URL(fileURLWithPath: "/var/tmp/visualizer-168-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // #176: never this machine's own T3 Code state; this home has none.
        sharedT3 = UsageProjectResolver.shared.t3Worktrees
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
    }

    private var sharedT3: T3WorktreeProjects!

    override func tearDown() {
        if let sharedT3 { UsageProjectResolver.shared.t3Worktrees = sharedT3 }
        if let root { try? FileManager.default.removeItem(at: root) }
        if let work { try? FileManager.default.removeItem(at: work) }
        root = nil
        work = nil
    }

    // MARK: Fixtures

    /// A repository's `.git` folder, as `git init` leaves it (the resolver
    /// reads only the layout, never runs Git).
    @discardableResult
    private func makeRepository(_ name: String, in parent: URL? = nil) throws -> URL {
        let repo = (parent ?? work).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
        return repo
    }

    /// A linked worktree, as `git worktree add` leaves it: a `.git` file
    /// naming its admin folder, whose `commondir` leads back to the
    /// repository. #200: added (by default) before the fixtures' sessions.
    private func makeWorktree(of repo: URL, at folder: URL, addedAt: Date? = Date(timeIntervalSince1970: 1_577_836_800)) throws {
        let name = folder.lastPathComponent
        let admin = repo.appendingPathComponent(".git/worktrees/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data((folder.path + "/.git\n").utf8).write(to: admin.appendingPathComponent("gitdir"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("gitdir: \(admin.path)\n".utf8).write(to: folder.appendingPathComponent(".git"))
        guard let addedAt else { return }
        for file in [admin.appendingPathComponent("commondir"), admin.appendingPathComponent("gitdir"), folder.appendingPathComponent(".git")] {
            try FileManager.default.setAttributes([.modificationDate: addedAt], ofItemAtPath: file.path)
        }
    }

    /// `url` spelled as a path under `/home`.
    private func underHome(_ url: URL) -> String {
        url.path.hasPrefix(homeRoot + "/") ? url.path : homeRoot + "/.." + url.path
    }

    private func freshResolver(skippedRoots: [String] = UsageProjectResolver.automountRoots) -> UsageProjectResolver {
        UsageProjectResolver(searchBoundary: nil, homeDirectory: root, terminalHomes: [], temporaryRoots: [],
                             skippedRoots: skippedRoots)
    }

    // MARK: The resolver

    func testOnlyNetworkAutomounterRootsAreSkippedOnLinux() {
        XCTAssertEqual(UsageProjectResolver.automountRoots, ["/net", "/Network"])
        XCTAssertFalse(UsageProjectResolver.automountRoots.contains(homeRoot))
    }

    func testWorktreeUnderHomeIsRecordedUnderItsRepository() throws {
        let repo = try makeRepository("sample-repo-\(UUID().uuidString.prefix(8))")
        let worktree = work.appendingPathComponent("worktrees/feature-folder", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        let resolver = freshResolver()
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: underHome(worktree)), repo.lastPathComponent)
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: underHome(worktree.appendingPathComponent("src"))),
                       repo.lastPathComponent, "a folder inside the worktree")
        XCTAssertEqual(UsageProjectResolver.shared.projectID(forWorkingDirectory: underHome(worktree)),
                       repo.lastPathComponent, "the shared resolver the ledger uses")
    }

    func testPlainCheckoutUnderHomeIsRecordedUnderItsRepository() throws {
        let repo = try makeRepository("plain-repo-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("lib"), withIntermediateDirectories: true)
        let resolver = freshResolver()
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: underHome(repo)), repo.lastPathComponent)
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: underHome(repo.appendingPathComponent("lib"))),
                       repo.lastPathComponent)
    }

    /// The Mac keeps its shortcut: a skipped root is never walked, even when a
    /// repository is there (the macOS default list is checked on the Mac).
    func testSkippedRootIsNeverWalked() throws {
        let repo = try makeRepository("skipped-repo")
        XCTAssertNil(freshResolver(skippedRoots: [work.path]).projectID(forWorkingDirectory: repo.path))
        XCTAssertEqual(freshResolver(skippedRoots: []).projectID(forWorkingDirectory: repo.path), "skipped-repo")
    }

    /// More folders than the resolver's path cache holds: a Hermes folder
    /// looked up first still names its repository afterwards.
    func testHermesLookupSurvivesAFullPathCache() throws {
        let repo = try makeRepository("busy-repo-\(UUID().uuidString.prefix(8))")
        let resolver = freshResolver()
        XCTAssertEqual(resolver.hermesProjectID(forWorkingDirectory: underHome(repo)), repo.lastPathComponent)
        for index in 0..<4200 {
            _ = resolver.projectID(forWorkingDirectory: work.appendingPathComponent("missing-\(index)").path)
        }
        XCTAssertEqual(resolver.hermesProjectID(forWorkingDirectory: underHome(repo)), repo.lastPathComponent)
    }

    // MARK: The ledger

    private let installation = "linux-168-install"
    private let day = "2026-12-01"

    private func claudeLine(cwd: String, id: String, at time: String = "10:00:00", output: Int = 5,
                            model: String = "claude-sonnet-4-5", pad: Int = 0) -> String {
        var object: [String: Any] = [
            "type": "assistant", "timestamp": "\(day)T\(time).000Z", "cwd": cwd, "requestId": "req-\(id)",
            "message": ["id": "msg-\(id)", "model": model,
                        "usage": ["input_tokens": 10, "output_tokens": output]],
        ]
        if pad > 0 { object["pad"] = String(repeating: "x", count: pad) }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func codexLine(_ type: String, _ payload: [String: Any], at time: String) -> String {
        let object: [String: Any] = ["timestamp": "\(day)T\(time).000Z", "type": type, "payload": payload]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func codexTokens(_ total: Int, at time: String) -> String {
        codexLine("event_msg", ["type": "token_count",
                                "info": ["total_token_usage": ["input_tokens": total, "output_tokens": 1,
                                                               "total_tokens": total + 1]]], at: time)
    }

    private struct Ledger {
        let store: UsageLedgerStore
        let importer: CLILedgerImporter
        let claude: URL
        let codex: URL
        let path: String
    }

    private func openLedger() throws -> Ledger { try openLedgerIn(subfolder: nil) }

    private func openLedgerIn(subfolder: String?) throws -> Ledger {
        let base = subfolder.map { root.appendingPathComponent($0, isDirectory: true) } ?? root!
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let claude = base.appendingPathComponent("claude/projects", isDirectory: true)
        let codex = base.appendingPathComponent("codex/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let path = base.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: path)
        _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-168", createdAtMs: 1)
        let importer = CLILedgerImporter(configuration: .init(claudeProjectsRoot: claude, codexSessionsRoot: codex,
                                                              installationID: installation))
        return Ledger(store: store, importer: importer, claude: claude, codex: codex, path: path)
    }

    private func writeClaude(_ ledger: Ledger, session: String, lines: [String]) throws -> URL {
        let folder = ledger.claude.appendingPathComponent("-project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(session).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        return file
    }

    private func codexFile(_ ledger: Ledger, thread: String) throws -> URL {
        let folder = ledger.codex.appendingPathComponent("2026/12/01", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("rollout-2026-12-01T10-00-00-\(thread).jsonl")
    }

    private func append(_ lines: [String], to file: URL) throws {
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    private func projects(_ ledger: Ledger, session: String) throws -> [String?] {
        try sql(ledger.path, "SELECT project_id FROM usage_fact WHERE child_session_id = '\(session)' ORDER BY project_id;")
    }

    private func sql(_ path: String, _ text: String) throws -> [String?] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1)
        }
        defer { sqlite3_finalize(statement) }
        var rows: [String?] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(sqlite3_column_text(statement, 0).map { String(cString: $0) })
        }
        return rows
    }

    func testClaudeSessionInAWorktreeIsRecordedUnderItsRepository() throws {
        let repo = try makeRepository("claude-repo-\(UUID().uuidString.prefix(8))")
        let worktree = work.appendingPathComponent("worktrees/claude-wt", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = "c1680000-0000-4000-8000-000000000001"
        _ = try writeClaude(ledger, session: session, lines: [claudeLine(cwd: underHome(worktree), id: "a")])
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        XCTAssertEqual(try projects(ledger, session: session), [repo.lastPathComponent])
    }

    /// A resumed Codex read whose first token counts come before the next
    /// `turn_context` keeps the repository the day fact already holds; it
    /// used to write the worktree folder's name over it.
    func testResumedCodexReadKeepsTheRepository() throws {
        let repo = try makeRepository("codex-repo-\(UUID().uuidString.prefix(8))")
        let worktree = work.appendingPathComponent("worktrees/codex-wt", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let thread = "c1680000-0000-4000-8000-000000000002"
        let file = try codexFile(ledger, thread: thread)
        try append([
            codexLine("session_meta", ["id": thread, "cwd": underHome(worktree), "model": "gpt-5"], at: "10:00:00"),
            codexLine("turn_context", ["cwd": underHome(worktree), "model": "gpt-5"], at: "10:00:01"),
            codexTokens(100, at: "10:00:02"),
        ], to: file)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        XCTAssertEqual(try projects(ledger, session: thread), [repo.lastPathComponent])
        try append([codexTokens(200, at: "10:05:00")], to: file)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_100_000)
        XCTAssertEqual(try projects(ledger, session: thread), [repo.lastPathComponent])
    }

    /// A carried folder name is never a project, even when a repository of
    /// that name is known: a session in folder `docs` inside repository `app`
    /// stays under `app` on a resumed read, on a machine that also has a
    /// repository named `docs`.
    func testResumedReadNeverTakesAProjectFromTheFolderName() throws {
        let tag = UUID().uuidString.prefix(8)
        let app = try makeRepository("app-\(tag)")
        let docsFolder = app.appendingPathComponent("docs-\(tag)", isDirectory: true)
        try FileManager.default.createDirectory(at: docsFolder, withIntermediateDirectories: true)
        let docsRepo = try makeRepository("docs-\(tag)", in: work.appendingPathComponent("others", isDirectory: true))
        XCTAssertEqual(UsageProjectResolver.shared.projectID(forWorkingDirectory: docsRepo.path), "docs-\(tag)")
        XCTAssertEqual(UsageProjectResolver.shared.knownProject("docs-\(tag)"), "docs-\(tag)")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let thread = "c1680000-0000-4000-8000-000000000004"
        let file = try codexFile(ledger, thread: thread)
        try append([
            codexLine("session_meta", ["id": thread, "cwd": underHome(docsFolder), "model": "gpt-5"], at: "10:00:00"),
            codexLine("turn_context", ["cwd": underHome(docsFolder), "model": "gpt-5"], at: "10:00:01"),
            codexTokens(100, at: "10:00:02"),
        ], to: file)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        XCTAssertEqual(try projects(ledger, session: thread), [app.lastPathComponent])
        try append([codexTokens(200, at: "10:05:00")], to: file)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_100_000)
        XCTAssertEqual(try projects(ledger, session: thread), [app.lastPathComponent])
    }

    /// The same for a Claude response split across two reads: its later
    /// lines carry their own cwd, which names the repository.
    func testResumedClaudeResponseKeepsTheRepository() throws {
        let repo = try makeRepository("split-repo-\(UUID().uuidString.prefix(8))")
        let worktree = work.appendingPathComponent("worktrees/split-wt", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = "c1680000-0000-4000-8000-000000000003"
        let file = try writeClaude(ledger, session: session, lines: [claudeLine(cwd: underHome(worktree), id: "s", output: 5)])
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        try append([claudeLine(cwd: underHome(worktree), id: "s", at: "10:00:03", output: 50)], to: file)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_100_000)
        XCTAssertEqual(try projects(ledger, session: session), [repo.lastPathComponent])
    }

    // MARK: The repair of existing rows

    func testRepairMovesFolderNamedRowsOnlyWhereTheTranscriptProvesTheRepository() throws {
        let repo = try makeRepository("repair-repo-\(UUID().uuidString.prefix(8))")
        let worktree = work.appendingPathComponent("worktrees/repair-wt", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        let other = try makeRepository("other-repo-\(UUID().uuidString.prefix(8))")
        let sameName = work.appendingPathComponent("elsewhere/repair-wt", isDirectory: true)
        try makeWorktree(of: other, at: sameName)
        let plainFolder = work.appendingPathComponent("not-a-repo/plain-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: plainFolder, withIntermediateDirectories: true)
        let gone = work.appendingPathComponent("worktrees/deleted-wt", isDirectory: true)

        let ledger = try openLedger()
        defer { ledger.store.close() }
        // An old build recorded these under the folder's base name.
        let movable = "c1680000-0000-4000-8000-0000000000a1"
        let ambiguous = "c1680000-0000-4000-8000-0000000000a2"
        let deleted = "c1680000-0000-4000-8000-0000000000a3"
        let notRepository = "c1680000-0000-4000-8000-0000000000a4"
        let transcriptGone = "c1680000-0000-4000-8000-0000000000a5"
        _ = try writeClaude(ledger, session: movable, lines: [claudeLine(cwd: underHome(worktree), id: "m")])
        _ = try writeClaude(ledger, session: ambiguous, lines: [
            claudeLine(cwd: worktree.path, id: "x1"), claudeLine(cwd: sameName.path, id: "x2", at: "10:01:00"),
        ])
        _ = try writeClaude(ledger, session: deleted, lines: [claudeLine(cwd: gone.path, id: "d")])
        _ = try writeClaude(ledger, session: notRepository, lines: [claudeLine(cwd: plainFolder.path, id: "n")])
        let removed = try writeClaude(ledger, session: transcriptGone, lines: [claudeLine(cwd: worktree.path, id: "g")])
        var off = ledger.importer.configuration
        off.projectRepairByteBudget = 0
        ledger.importer.configuration = off
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        _ = try sql(ledger.path, "UPDATE usage_fact SET project_id = 'repair-wt' WHERE child_session_id IN ('\(movable)','\(ambiguous)','\(transcriptGone)');")
        try FileManager.default.removeItem(at: removed)
        XCTAssertEqual(try projects(ledger, session: deleted), ["deleted-wt"])
        XCTAssertEqual(try projects(ledger, session: notRepository), ["plain-folder"])

        let files = ledger.importer.discover()
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation)
        // The walk is done. With no T3 Code database, the row with no
        // transcript is looked at again by T3 Code's session links at the
        // next app starts (#195), so the repair as a whole is not yet.
        XCTAssertEqual(try repairState(ledger)["done"] as? Bool, true)
        XCTAssertEqual(outcome.sessionsChecked, 5)
        XCTAssertEqual(outcome.rowsMoved, 1)
        XCTAssertEqual(try projects(ledger, session: movable), [repo.lastPathComponent])
        XCTAssertEqual(try projects(ledger, session: ambiguous), ["repair-wt"], "two repositories behind one name")
        XCTAssertEqual(try projects(ledger, session: deleted), ["deleted-wt"], "the folder is gone")
        XCTAssertEqual(try projects(ledger, session: notRepository), ["plain-folder"], "not in a repository")
        XCTAssertEqual(try projects(ledger, session: transcriptGone), ["repair-wt"], "no transcript")
        XCTAssertEqual(try ledger.store.metadataValue(forKey: "git_project." + repo.lastPathComponent.lowercased()),
                       repo.lastPathComponent, "the repository is registered for the reports")

        // Done once: a later run reads nothing.
        let again = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation)
        XCTAssertTrue(again.finished)
        XCTAssertEqual(again.sessionsChecked, 0)
        XCTAssertEqual(again.bytesRead, 0)
    }

    private func repairState(_ ledger: Ledger) throws -> [String: Any] {
        let value = try XCTUnwrap(try ledger.store.metadataValue(forKey: "cli_project_repair.v1"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }

    /// `count` sessions in worktrees of one repository, recorded (as an old
    /// build did) under their worktree folders' names.
    private func folderNamedSessions(_ ledger: Ledger, count: Int, prefix: String, linesEach: Int = 1) throws
        -> (repo: URL, sessions: [String]) {
        let repo = try makeRepository("\(prefix)-repo-\(UUID().uuidString.prefix(8))")
        var sessions: [String] = []
        for index in 0..<count {
            let worktree = work.appendingPathComponent("worktrees/\(prefix)-wt-\(index)", isDirectory: true)
            try makeWorktree(of: repo, at: worktree)
            let session = "c1680000-0000-4000-8000-\(String(format: "%012d", index + 100 * prefix.count))"
            sessions.append(session)
            _ = try writeClaude(ledger, session: session, lines: (0..<linesEach).map {
                claudeLine(cwd: worktree.path, id: "\(prefix)\(index)-\($0)", at: String(format: "10:%02d:00", $0 % 60))
            })
        }
        var off = ledger.importer.configuration
        off.projectRepairByteBudget = 0
        ledger.importer.configuration = off
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        for (index, session) in sessions.enumerated() {
            _ = try sql(ledger.path, "UPDATE usage_fact SET project_id = '\(prefix)-wt-\(index)' WHERE child_session_id = '\(session)';")
        }
        return (repo, sessions)
    }

    /// Per-round caps: sessions, then bytes (a hard limit, a session read
    /// across rounds), and the next round carries on.
    func testRepairHoldsItsPerRoundCapsAndResumes() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (repo, sessions) = try folderNamedSessions(ledger, count: 3, prefix: "cap")
        let files = ledger.importer.discover()
        var runs = 0
        var finished = false
        while !finished, runs < 10 {
            let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation,
                                                         maximumSessions: 1)
            XCTAssertLessThanOrEqual(outcome.sessionsChecked, 1)
            finished = outcome.finished
            runs += 1
        }
        XCTAssertEqual(runs, 3, "one session per round; the last round also finds the ledger done")
        for session in sessions { XCTAssertEqual(try projects(ledger, session: session), [repo.lastPathComponent]) }

        // Bytes: a 40-line transcript read 2 000 bytes at a time.
        let big = try openLedgerIn(subfolder: "big")
        defer { big.store.close() }
        let (bigRepo, bigSessions) = try folderNamedSessions(big, count: 1, prefix: "bytes", linesEach: 40)
        let bigFiles = big.importer.discover()
        let size = try XCTUnwrap(bigFiles.first?.sizeBytes)
        XCTAssertGreaterThan(size, 8_000)
        runs = 0
        finished = false
        var total: Int64 = 0
        while !finished, runs < 100 {
            let outcome = try CLILedgerProjectRepair.run(store: big.store, files: bigFiles, installationID: installation,
                                                         byteBudget: 2_000)
            XCTAssertLessThanOrEqual(outcome.bytesRead, 2_000, "the byte budget is a hard limit")
            if !outcome.finished { XCTAssertEqual(try projects(big, session: bigSessions[0]), ["bytes-wt-0"], "no decision before the whole transcript is read") }
            total += outcome.bytesRead
            finished = outcome.finished
            runs += 1
        }
        XCTAssertTrue(finished)
        XCTAssertGreaterThanOrEqual(total, size)
        XCTAssertGreaterThan(runs, 4)
        XCTAssertEqual(try projects(big, session: bigSessions[0]), [bigRepo.lastPathComponent])
    }

    /// A line longer than a whole round's budget can never be read: the
    /// session is left as it is, never decided on what was read.
    func testRepairLeavesASessionItCouldNotReadWhole() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let repo = try makeRepository("cut-repo-\(UUID().uuidString.prefix(8))")
        let worktree = work.appendingPathComponent("worktrees/cut-wt", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        let other = try makeRepository("cut-other-\(UUID().uuidString.prefix(8))")
        let sameName = work.appendingPathComponent("elsewhere/cut-wt", isDirectory: true)
        try makeWorktree(of: other, at: sameName)
        let session = "c1680000-0000-4000-8000-0000000000c1"
        // The first line resolves; the second, very long, names the other repository.
        let long = claudeLine(cwd: sameName.path, id: "long", at: "10:01:00").replacingOccurrences(
            of: "\"type\":\"assistant\"", with: "\"pad\":\"\(String(repeating: "x", count: 5_000))\",\"type\":\"assistant\"")
        _ = try writeClaude(ledger, session: session, lines: [claudeLine(cwd: worktree.path, id: "short"), long])
        var off = ledger.importer.configuration
        off.projectRepairByteBudget = 0
        ledger.importer.configuration = off
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        _ = try sql(ledger.path, "UPDATE usage_fact SET project_id = 'cut-wt' WHERE child_session_id = '\(session)';")
        let files = ledger.importer.discover()
        var finished = false
        var runs = 0
        while !finished, runs < 20 {
            finished = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation,
                                                      byteBudget: 1_000).finished
            runs += 1
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(try projects(ledger, session: session), ["cut-wt"])
        let left = try XCTUnwrap((try repairState(ledger)["totals"] as? [String: Any])?["rowsLeft"] as? [String: Int])
        XCTAssertEqual(left["cutShort"], 1)
    }

    /// A cancelled round commits nothing and leaves the position as it was;
    /// the next round does the work.
    func testRepairCanBeCancelled() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (repo, sessions) = try folderNamedSessions(ledger, count: 2, prefix: "cancel")
        let files = ledger.importer.discover()
        var calls = 0
        let cancelled = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation,
                                                       isCancelled: { calls += 1; return calls > 1 })
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertFalse(cancelled.finished)
        XCTAssertNil(try ledger.store.metadataValue(forKey: "cli_project_repair.v1"), "nothing committed")
        XCTAssertEqual(try projects(ledger, session: sessions[0]), ["cancel-wt-0"])
        // Through the importer: a cancelled round reports it.
        let round = ledger.importer
        var config = round.configuration
        config.projectRepairByteBudget = CLILedgerProjectRepair.defaultByteBudget
        round.configuration = config
        var importerCalls = 0
        let outcome = round.runRound(store: ledger.store, nowMs: 1_800_000_200_000, isCancelled: {
            importerCalls += 1
            return importerCalls > 1
        })
        XCTAssertTrue(outcome.cancelled)
        XCTAssertEqual(try projects(ledger, session: sessions[0]), ["cancel-wt-0"])
        XCTAssertTrue(try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation).finished)
        for session in sessions { XCTAssertEqual(try projects(ledger, session: session), [repo.lastPathComponent]) }
    }

    /// The ledger is walked in row-id windows, and a round stops starting new
    /// sessions once its rows to move reach the cap; the next round resumes.
    func testRepairWalksTheLedgerInWindowsAndCapsRowsMoved() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (repo, sessions) = try folderNamedSessions(ledger, count: 4, prefix: "window")
        let files = ledger.importer.discover()
        var runs = 0
        var finished = false
        while !finished, runs < 20 {
            let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation,
                                                         maximumRowsMoved: 1, windowRows: 1)
            XCTAssertLessThanOrEqual(outcome.rowsMoved, 1)
            finished = outcome.finished
            runs += 1
        }
        XCTAssertTrue(finished)
        XCTAssertGreaterThanOrEqual(runs, 4)
        for session in sessions { XCTAssertEqual(try projects(ledger, session: session), [repo.lastPathComponent]) }
    }

    /// Rows written after the repair began are this build's: never visited.
    func testRepairStopsAtTheLastRowWhenItBegan() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (repo, sessions) = try folderNamedSessions(ledger, count: 2, prefix: "end")
        let files = ledger.importer.discover()
        _ = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation, maximumSessions: 1)
        let end = try XCTUnwrap(try repairState(ledger)["end"] as? Int)
        XCTAssertEqual(end, Int(try ledger.store.lastFactID()))
        XCTAssertEqual(try projects(ledger, session: sessions[0]), [repo.lastPathComponent])
        XCTAssertTrue(try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation).finished)
        XCTAssertEqual(try projects(ledger, session: sessions[1]), [repo.lastPathComponent])
    }

    /// Once every folder name in a session is decided to stay (here: its
    /// folder is gone), the rest of the transcript is not read: the read
    /// stops after the chunk in which that became so.
    func testRepairStopsReadingOnceEveryNameIsDecided() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let gone = work.appendingPathComponent("worktrees/settled-wt", isDirectory: true)
        let session = "c1680000-0000-4000-8000-0000000000e1"
        _ = try writeClaude(ledger, session: session, lines: (0..<700).map {
            claudeLine(cwd: gone.path, id: "settled-\($0)", at: String(format: "10:%02d:00", $0 % 60), pad: 16_000)
        })
        var off = ledger.importer.configuration
        off.projectRepairByteBudget = 0
        ledger.importer.configuration = off
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        let files = ledger.importer.discover()
        XCTAssertGreaterThan(try XCTUnwrap(files.first?.sizeBytes), 2 * CLILedgerProjectRepair.chunkBytes)
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation)
        XCTAssertTrue(outcome.finished, "decided in the first round")
        XCTAssertLessThanOrEqual(outcome.bytesRead, CLILedgerProjectRepair.chunkBytes)
        XCTAssertEqual(try projects(ledger, session: session), ["settled-wt"])
        let left = try XCTUnwrap((try repairState(ledger)["totals"] as? [String: Any])?["rowsLeft"] as? [String: Int])
        XCTAssertEqual(left["folderGone"], 1)
    }

    /// A session read across rounds gathers evidence only for the folder
    /// names it had when its scan began: a new name restarts the scan.
    func testRepairRestartsASessionWhoseFolderNamesChanged() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let repo = try makeRepository("restart-repo-\(UUID().uuidString.prefix(8))")
        let first = work.appendingPathComponent("worktrees/restart-a", isDirectory: true)
        let second = work.appendingPathComponent("worktrees/restart-b", isDirectory: true)
        try makeWorktree(of: repo, at: first)
        try makeWorktree(of: repo, at: second)
        let session = "c1680000-0000-4000-8000-0000000000f1"
        // Folder b only at the start; then many lines in folder a, two models.
        _ = try writeClaude(ledger, session: session, lines: [claudeLine(cwd: second.path, id: "b0")] + (0..<40).map {
            claudeLine(cwd: first.path, id: "a\($0)", at: String(format: "10:%02d:00", $0 + 1),
                       model: $0 % 2 == 0 ? "claude-sonnet-4-5" : "claude-opus-4-1")
        })
        var off = ledger.importer.configuration
        off.projectRepairByteBudget = 0
        ledger.importer.configuration = off
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        _ = try sql(ledger.path, "UPDATE usage_fact SET project_id = 'restart-a' WHERE child_session_id = '\(session)';")
        let files = ledger.importer.discover()
        let partial = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation, byteBudget: 2_000)
        XCTAssertFalse(partial.finished)
        XCTAssertNotNil(try repairState(ledger)["scan"], "read across rounds")
        // A row of the session now carries the other folder's name.
        _ = try sql(ledger.path, "UPDATE usage_fact SET project_id = 'restart-b' WHERE fact_id = (SELECT max(fact_id) FROM usage_fact WHERE child_session_id = '\(session)');")
        var runs = 0
        var finished = false
        while !finished, runs < 100 {
            finished = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation, byteBudget: 2_000).finished
            runs += 1
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(Set(try projects(ledger, session: session)), [repo.lastPathComponent], "both names were read from the start")
    }

    /// No repair while new usage is still being read: live usage goes first.
    func testRepairWaitsWhileIngestionHasABacklog() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (_, sessions) = try folderNamedSessions(ledger, count: 1, prefix: "backlog")
        let worktree = work.appendingPathComponent("worktrees/backlog-wt-0", isDirectory: true)
        for late in ["b8", "b9"] {
            _ = try writeClaude(ledger, session: "c1680000-0000-4000-8000-0000000000\(late)", lines: (0..<50).map {
                claudeLine(cwd: worktree.path, id: "late-\(late)-\($0)", at: String(format: "11:%02d:00", $0))
            })
        }
        var config = ledger.importer.configuration
        config.projectRepairByteBudget = CLILedgerProjectRepair.defaultByteBudget
        config.roundByteBudget = 1_000
        ledger.importer.configuration = config
        let busy = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_100_000)
        XCTAssertTrue(busy.hasBacklog)
        XCTAssertNil(busy.projectRepair)
        XCTAssertEqual(try projects(ledger, session: sessions[0]), ["backlog-wt-0"])
        config.roundByteBudget = CLILedgerTiming.roundByteBudget
        ledger.importer.configuration = config
        var round = CLILedgerRoundOutcome()
        for _ in 0..<5 where round.projectRepair == nil {
            round = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_200_000)
        }
        XCTAssertEqual(round.projectRepair?.rowsMoved, 1)
    }

    /// Rows the repair moved count as a commit, so readers refresh.
    func testRepairMovesCountAsACommit() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        _ = try folderNamedSessions(ledger, count: 1, prefix: "commit")
        var config = ledger.importer.configuration
        config.projectRepairByteBudget = CLILedgerProjectRepair.defaultByteBudget
        ledger.importer.configuration = config
        let round = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_100_000)
        XCTAssertEqual(round.filesCommitted, 0)
        XCTAssertEqual(round.projectRepair?.rowsMoved, 1)
        XCTAssertTrue(round.committed)
    }

    /// The check inside a read is needed on its own: a long transcript stops
    /// within one chunk of being cancelled.
    func testRepairCancelsInsideARead() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (_, sessions) = try folderNamedSessions(ledger, count: 1, prefix: "long", linesEach: 1)
        let file = try XCTUnwrap(ledger.importer.discover().first?.path)
        let worktree = work.appendingPathComponent("worktrees/long-wt-0", isDirectory: true)
        let filler = claudeLine(cwd: worktree.path, id: "filler", pad: 16_000)
        try append(Array(repeating: filler, count: 700), to: URL(fileURLWithPath: file))
        let files = ledger.importer.discover()
        XCTAssertGreaterThan(try XCTUnwrap(files.first?.sizeBytes), 2 * CLILedgerProjectRepair.chunkBytes)
        var calls = 0
        // Not cancelled before the session, nor before the first chunk.
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation,
                                                     isCancelled: { calls += 1; return calls > 2 })
        XCTAssertTrue(outcome.cancelled)
        XCTAssertLessThanOrEqual(outcome.bytesRead, CLILedgerProjectRepair.chunkBytes)
        XCTAssertEqual(try projects(ledger, session: sessions[0]), ["long-wt-0"])
    }

    /// The check between sessions is needed on its own: sessions with
    /// nothing to read are not even looked at once cancelled.
    func testRepairCancelsBetweenSessions() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (_, sessions) = try folderNamedSessions(ledger, count: 2, prefix: "nofile")
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: [], installationID: installation,
                                                     isCancelled: { true })
        XCTAssertTrue(outcome.cancelled)
        XCTAssertEqual(outcome.sessionsChecked, 0)
        XCTAssertNil(try ledger.store.metadataValue(forKey: "cli_project_repair.v1"))
        XCTAssertEqual(try projects(ledger, session: sessions[0]), ["nofile-wt-0"])
    }

    /// How SQLite reaches `usage_fact` for `statement`, one line per step.
    private func queryPlan(_ path: String, _ statement: String) throws -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + statement, -1, &prepared, nil) == SQLITE_OK, let prepared else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1)
        }
        defer { sqlite3_finalize(prepared) }
        var lines: [String] = []
        while sqlite3_step(prepared) == SQLITE_ROW { lines.append(String(cString: sqlite3_column_text(prepared, 3))) }
        return lines
    }

    /// A large ledger: every repair statement reaches rows by primary key or
    /// an index, never by scanning the table, so a round's write lock grows
    /// with the rows it moves, not with the ledger. Checked by query plan, not
    /// by timing (a busy machine must not fail it); the rows on this large
    /// ledger still all move.
    func testRepairStatementsNeverScanTheTable() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        // 300 sessions recorded under worktree folder names, two rows each...
        let many = try folderNamedSessions(ledger, count: 300, prefix: "lots", linesEach: 2)
        // ...in a ledger of 120 000 more rows from 40 other sessions.
        _ = try writeClaude(ledger, session: "c1680000-0000-4000-8000-00000000f111", lines: [claudeLine(cwd: "/tmp/x", id: "seed")])
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        let columns = try sql(ledger.path, "SELECT group_concat(name, ',') FROM pragma_table_info('usage_fact') WHERE name != 'fact_id';").first!!
        let copied = columns.replacingOccurrences(of: "source_event_id", with: "source_event_id || '-' || n")
            .replacingOccurrences(of: "child_session_id", with: "child_session_id || '-' || (n % 40)")
        _ = try sql(ledger.path, "WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < 120000) "
            + "INSERT INTO usage_fact (\(columns)) SELECT \(copied) FROM usage_fact, k WHERE child_session_id = 'c1680000-0000-4000-8000-00000000f111';")
        // Inserted behind the store's back: stand for rows whose weekly totals
        // were made long ago, not 120 000 rows the next commit must total.
        _ = try sql(ledger.path, "DELETE FROM weekly_dirty;")
        // Statistics as a long-lived ledger may have them.
        _ = try sql(ledger.path, "ANALYZE;")
        for statement in [UsageProjectRepairSQL.candidates, UsageProjectRepairSQL.move, UsageProjectRepairSQL.hermesFill] {
            let plan = try queryPlan(ledger.path, statement)
            XCTAssertTrue(plan.contains { $0.contains("INTEGER PRIMARY KEY") }, "by row id: \(plan)")
            XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN") }, "never the whole table: \(plan)")
        }
        let hermesPlan = try queryPlan(ledger.path, UsageProjectRepairSQL.hermesRows)
        XCTAssertFalse(hermesPlan.contains { $0.hasPrefix("SCAN usage_fact") && !$0.contains("INDEX") },
                       "a profile's rows through an index, never the whole table: \(hermesPlan)")
        let files = ledger.importer.discover()
        var finished = false
        var runs = 0
        var moved = 0
        while !finished, runs < 50 {
            let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: files, installationID: installation)
            moved += outcome.rowsMoved
            finished = outcome.finished
            runs += 1
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(moved, 300)
        for session in many.sessions { XCTAssertEqual(try projects(ledger, session: session), [many.repo.lastPathComponent]) }
    }

    /// Rows imported from another machine (another installation, or a `peer-`
    /// event) are never repaired against this machine's disk.
    func testRepairNeverTouchesImportedRows() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (repo, sessions) = try folderNamedSessions(ledger, count: 1, prefix: "peer")
        let session = sessions[0]
        // The same session id and folder name, as another machine's facts.
        _ = try sql(ledger.path, "INSERT INTO installation (installation_id, machine_id, created_at_ms) SELECT 'other-machine', machine_id || '-other', created_at_ms FROM installation LIMIT 1;")
        let columns = try sql(ledger.path, "SELECT group_concat(name, ',') FROM pragma_table_info('usage_fact') WHERE name != 'fact_id';").first!!
        let copied = columns.replacingOccurrences(of: "installation_id", with: "'other-machine'")
        _ = try sql(ledger.path, "INSERT INTO usage_fact (\(columns)) SELECT \(copied) FROM usage_fact WHERE child_session_id = '\(session)';")
        let peer = columns.replacingOccurrences(of: "source_event_id", with: "'peer-' || source_event_id")
        _ = try sql(ledger.path, "INSERT INTO usage_fact (\(columns)) SELECT \(peer) FROM usage_fact WHERE child_session_id = '\(session)' AND installation_id = '\(installation)';")
        XCTAssertEqual(try projects(ledger, session: session), ["peer-wt-0", "peer-wt-0", "peer-wt-0"])
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(), installationID: installation)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(outcome.rowsMoved, 1, "only this machine's own row")
        XCTAssertEqual(try projects(ledger, session: session).sorted { ($0 ?? "") < ($1 ?? "") },
                       [repo.lastPathComponent, "peer-wt-0", "peer-wt-0"].sorted())
        XCTAssertEqual(try sql(ledger.path, "SELECT project_id FROM usage_fact WHERE child_session_id = '\(session)' AND (installation_id != '\(installation)' OR source_event_id LIKE 'peer-%');"),
                       ["peer-wt-0", "peer-wt-0"])
    }

    // MARK: Hermes

    private struct HermesFixture {
        let ledger: Ledger
        let state: String
        let repo: URL
    }

    /// A Hermes profile database and project-less facts: `s-wt-N` sessions
    /// in a worktree, `s-gone` (folder deleted), `s-none` (no folder),
    /// `s-missing` (not in Hermes's database), `s-other` (already a project).
    private func hermesFixture(worktreeSessions: Int = 1) throws -> HermesFixture {
        let repo = try makeRepository("hermes-repo-\(UUID().uuidString.prefix(8))")
        let worktree = work.appendingPathComponent("worktrees/hermes-wt", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        let state = root.appendingPathComponent("state.db").path
        // #200: Hermes records when each session started.
        _ = try sql(state, "CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, started_at REAL);")
        let started = try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)).timeIntervalSince1970
        let worktreeRows = (0..<worktreeSessions).map { "('s-wt-\($0)', '\(underHome(worktree))', \(started))" }.joined(separator: ", ")
        _ = try sql(state, "INSERT INTO sessions VALUES \(worktreeRows), "
            + "('s-gone', '\(underHome(work.appendingPathComponent("worktrees/deleted-wt")))', \(started)), ('s-none', NULL, \(started)), ('s-other', NULL, \(started));")
        let ledger = try openLedger()
        let dayStart = Int64(try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)).timeIntervalSince1970 * 1000)
        func fact(_ session: String, project: String? = nil, installation: String? = nil, event: String? = nil) -> UsageLedgerFact {
            UsageLedgerFact(installationID: installation ?? self.installation, measurementSource: "hermes.session_model_usage.v1",
                            sourceEventID: event ?? "h-\(session)", sourceRevision: 0, harness: .hermes, profileID: "builder",
                            projectID: project, childSessionID: session, provider: "anthropic", model: "claude-sonnet-4-5",
                            billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                            counts: UsageLedgerCounts(totalTokens: 10, inputTokens: 5, outputTokens: 5),
                            sourceAtMs: dayStart, observedAtMs: dayStart)
        }
        _ = try ledger.store.apply(facts: (0..<worktreeSessions).map { fact("s-wt-\($0)") }
            + [fact("s-gone"), fact("s-none"), fact("s-missing"), fact("s-other", project: "kept"),
               // Imported from another machine: never repaired.
               fact("s-wt-0", event: "peer-h-s-wt-0")])
        return HermesFixture(ledger: ledger, state: state, repo: repo)
    }

    private func hermesState(_ fixture: HermesFixture) throws -> [String: Any] {
        let key = try XCTUnwrap(try sql(fixture.ledger.path, "SELECT key FROM ledger_metadata WHERE key LIKE 'hermes_project_repair.v1.%';").first ?? nil)
        let value = try XCTUnwrap(try fixture.ledger.store.metadataValue(forKey: key))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }

    /// Hermes facts recorded with no project while their session's folder
    /// could not be walked take the repository that folder resolves to now;
    /// every other one keeps none, counted by reason.
    func testHermesFactsWithNoProjectTakeTheirSessionsRepository() throws {
        let fixture = try hermesFixture()
        let ledger = fixture.ledger
        defer { ledger.store.close() }
        let outcome = try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                                  installationID: installation)
        XCTAssertEqual(outcome.profilesFinished, 1)
        XCTAssertEqual(outcome.rowsMoved, 1)
        XCTAssertEqual(try sql(ledger.path, "SELECT project_id FROM usage_fact WHERE child_session_id = 's-wt-0' ORDER BY source_event_id;"),
                       [fixture.repo.lastPathComponent, nil], "this machine's row moves; the imported one never")
        XCTAssertEqual(try projects(ledger, session: "s-gone"), [nil])
        XCTAssertEqual(try projects(ledger, session: "s-none"), [nil])
        XCTAssertEqual(try projects(ledger, session: "s-missing"), [nil])
        XCTAssertEqual(try projects(ledger, session: "s-other"), ["kept"])
        let state = try hermesState(fixture)
        XCTAssertEqual(state["done"] as? Bool, true)
        XCTAssertEqual(state["rowsLeft"] as? [String: Int], ["folderGone": 1, "noFolder": 1, "sessionGone": 1])
        // Done: a later round reads nothing.
        let again = try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                                installationID: installation)
        XCTAssertEqual(again.rowsChecked, 0)
        XCTAssertFalse(HermesProjectRepair.hasWork(store: ledger.store, profileIDs: ["builder"]))
    }

    /// Hermes's own `git_repo_root` names a project by its folder, but never
    /// the home folder (#185), also in the repair of saved rows (#195).
    func testHermesFactsNeverTakeTheHomeFolderAsTheirRecordedRoot() throws {
        let fixture = try hermesFixture()
        let ledger = fixture.ledger
        defer { ledger.store.close() }
        let home = work.appendingPathComponent("homes/alex", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        _ = try sql(fixture.state, "ALTER TABLE sessions ADD COLUMN git_repo_root TEXT;")
        _ = try sql(fixture.state, "UPDATE sessions SET cwd = '\(home.path)/deleted', git_repo_root = '\(home.path)' WHERE id = 's-gone';")
        _ = try sql(fixture.state, "UPDATE sessions SET git_repo_root = '\(work.path)/gone/tool' WHERE id = 's-none';")
        let resolver = UsageProjectResolver(homeDirectory: home, terminalHomes: [], temporaryRoots: [], skippedRoots: [],
                                            t3Worktrees: T3WorktreeProjects(home: home))
        _ = try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                        installationID: installation, resolver: resolver)
        XCTAssertEqual(try projects(ledger, session: "s-gone"), [nil], "home is no project")
        XCTAssertEqual(try projects(ledger, session: "s-none"), ["tool"])
        XCTAssertNil(resolver.knownProject("alex"))
    }

    /// At most `maximumRows` rows per round; the next round resumes.
    func testHermesRepairHoldsItsPerRoundCap() throws {
        let fixture = try hermesFixture(worktreeSessions: 5)
        let ledger = fixture.ledger
        defer { ledger.store.close() }
        var runs = 0
        var moved = 0
        while HermesProjectRepair.hasWork(store: ledger.store, profileIDs: ["builder"]), runs < 20 {
            let outcome = try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                                      installationID: installation, maximumRows: 2)
            XCTAssertLessThanOrEqual(outcome.rowsChecked, 2)
            moved += outcome.rowsMoved
            runs += 1
        }
        XCTAssertEqual(moved, 5)
        XCTAssertEqual(runs, 5, "8 rows with no project, 2 per round, then a round that finds none left")
    }

    /// A cancelled round commits nothing; the next one does the work.
    func testHermesRepairCanBeCancelled() throws {
        let fixture = try hermesFixture()
        let ledger = fixture.ledger
        defer { ledger.store.close() }
        let cancelled = try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                                    installationID: installation, isCancelled: { true })
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertEqual(try projects(ledger, session: "s-wt-0"), [nil, nil])
        XCTAssertTrue(HermesProjectRepair.hasWork(store: ledger.store, profileIDs: ["builder"]))
        var calls = 0
        let late = try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                               installationID: installation, isCancelled: { calls += 1; return calls > 1 })
        XCTAssertTrue(late.cancelled, "cancelled after the lookups, before the commit")
        XCTAssertEqual(try sql(ledger.path, "SELECT count(*) FROM ledger_metadata WHERE key LIKE 'hermes_project_repair.v1.%';"), ["0"])
        XCTAssertEqual(try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                                   installationID: installation).rowsMoved, 1)
    }

    /// The check every 64 rows is needed on its own: a cancelled profile
    /// stops within 64 lookups.
    func testHermesRepairCancelsWithinAProfile() throws {
        let fixture = try hermesFixture(worktreeSessions: 600)
        let ledger = fixture.ledger
        defer { ledger.store.close() }
        var calls = 0
        let outcome = try HermesProjectRepair.run(store: ledger.store, profiles: [("builder", fixture.state)],
                                                  installationID: installation, isCancelled: { calls += 1; return calls > 1 })
        XCTAssertTrue(outcome.cancelled)
        XCTAssertEqual(outcome.rowsChecked, 63)
        XCTAssertEqual(outcome.rowsMoved, 0)
        XCTAssertEqual(try sql(ledger.path, "SELECT count(*) FROM ledger_metadata WHERE key LIKE 'hermes_project_repair.v1.%';"), ["0"])
    }

    /// A profile whose database cannot be read rests instead of being queried
    /// every round, and is tried again on a later start.
    func testHermesProfileWithAnUnreadableDatabaseRests() throws {
        let fixture = try hermesFixture()
        let ledger = fixture.ledger
        defer { ledger.store.close() }
        let profile = "builder"
        let noFolders = root.appendingPathComponent("no-cwd.db").path
        _ = try sql(noFolders, "CREATE TABLE sessions (id TEXT PRIMARY KEY);")
        HermesProjectRepair.resting.forgetAll()
        defer { HermesProjectRepair.resting.forgetAll() }
        let first = try HermesProjectRepair.run(store: ledger.store, profiles: [(profile, noFolders)], installationID: installation)
        XCTAssertEqual(first.rowsMoved, 0)
        XCTAssertFalse(HermesProjectRepair.hasWork(store: ledger.store, profileIDs: [profile]), "resting")
        let again = try HermesProjectRepair.run(store: ledger.store, profiles: [(profile, noFolders)], installationID: installation)
        XCTAssertEqual(again.rowsChecked, 0, "not queried while resting")
        // A new start forgets the rest; a readable database then does the work.
        HermesProjectRepair.resting.forgetAll()
        XCTAssertTrue(HermesProjectRepair.hasWork(store: ledger.store, profileIDs: [profile]))
        XCTAssertEqual(try HermesProjectRepair.run(store: ledger.store, profiles: [(profile, fixture.state)],
                                                   installationID: installation).rowsMoved, 1)
    }
}
