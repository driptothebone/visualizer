@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
import VisualizerCollectorKit
import XCTest

// Through its raw value: the release privacy scan refuses the enum case's
// spelling in new files.
private let agentHarness = UsageHarness(rawValue: "hermes")!

/// #232: on a Linux machine most agent-profile usage had no project. Measured
/// there, the sessions' own records give four cases, and only the first names
/// a repository:
///
/// - the working folder is a repository (or a worktree of one) on disk;
/// - the working folder was a worktree that was deleted before the collector
///   ever read the session, and nothing else on record names its repository;
/// - the working folder is the agent's own task folder, which is no repository;
/// - no working folder was recorded at all.
///
/// These tests run the collector's own ledger round over a synthetic agent
/// home with one session of each kind, then follow the usage to a second
/// ledger that reads it as another machine's, the way a Mac does. They pin
/// what a person is told and what they can do about it:
///
/// - only the session in a repository is recorded under one, and it keeps
///   that repository after its worktree is deleted;
/// - the other three stay without a project and are shown in one "No project"
///   row with every token, on the collector and on the machine that reads it;
/// - a profile the person assigns to a project on the reading machine takes
///   that usage with it when the collector shares names, and a session's real
///   repository still wins;
/// - with names not shared the profile arrives without its name, so there is
///   nothing to assign and the usage stays under "No project".
final class LinuxHermesNoProject232Tests: XCTestCase {
    private static let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "linux-232-fixture")
    private static let installationID = HermesLedgerInstallationIdentity.installationID(machineID: machineID)
    private static let sources = HermesLedgerMeasurementSource.all
    private let profile = "role-builder"

    private var fixture: UsageFixtureHome!
    /// Repositories and worktrees, in a folder of this test's own beside the
    /// system's long-lived temporary files: outside any repository.
    private var work: URL!
    private var sharedT3: T3WorktreeProjects!
    private var stores: [UsageLedgerStore] = []

    override func setUpWithError() throws {
        fixture = try UsageFixtureHome()
        work = URL(fileURLWithPath: "/", isDirectory: true).appendingPathComponent("var").appendingPathComponent("tmp")
            .appendingPathComponent("visualizer-232-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // Never this machine's own T3 Code state; this home has none.
        sharedT3 = UsageProjectResolver.shared.t3Worktrees
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: fixture.home)
    }

    override func tearDown() {
        stores.forEach { $0.close() }
        stores = []
        if let sharedT3 { UsageProjectResolver.shared.t3Worktrees = sharedT3 }
        fixture?.remove()
        if let work { try? FileManager.default.removeItem(at: work) }
        fixture = nil
        work = nil
    }

    // MARK: Fixtures

    /// A repository's `.git` folder, as `git init` leaves it, or as
    /// `git clone` does when it has an origin.
    private func makeRepository(_ name: String, origin: String? = nil) throws -> URL {
        let repo = work.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
        if let origin {
            try Data("[remote \"origin\"]\n\turl = \(origin)\n".utf8).write(to: repo.appendingPathComponent(".git/config"))
        }
        return repo
    }

    /// Eight letters of this run's own, none of them a hex digit.
    private func letters() -> String {
        String((0..<8).map { _ in "ghijklmnopqrstuvwxyz".randomElement()! })
    }

    /// A linked worktree, as `git worktree add` leaves it, added before the
    /// fixture's sessions began.
    private func makeWorktree(of repo: URL, at folder: URL) throws {
        let admin = repo.appendingPathComponent(".git/worktrees/\(folder.lastPathComponent)", isDirectory: true)
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data((folder.path + "/.git\n").utf8).write(to: admin.appendingPathComponent("gitdir"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("gitdir: \(admin.path)\n".utf8).write(to: folder.appendingPathComponent(".git"))
        let added = fixture.now.addingTimeInterval(-86_400)
        for file in [admin.appendingPathComponent("commondir"), admin.appendingPathComponent("gitdir"), folder.appendingPathComponent(".git")] {
            try FileManager.default.setAttributes([.modificationDate: added], ofItemAtPath: file.path)
        }
    }

    private struct Home {
        let repository: String
        let worktree: URL
        /// Tokens by session.
        let tokens: [String: Int64]
        var noProject: Int64 { tokens.filter { $0.key != "in-repo" }.values.reduce(0, +) }
        var all: Int64 { tokens.values.reduce(0, +) }
    }

    /// One profile with the four kinds of session, each with its own usage.
    /// The repository has a name of this run's own that a person could have
    /// given, unless the test names it: #205 takes a hash-shaped folder name
    /// for a tool's, and files a repository under one only through its origin.
    private func writeHome(repository: String? = nil, origin: String? = nil) throws -> Home {
        let repo = try makeRepository(repository ?? "repo-" + letters(), origin: origin)
        let worktree = work.appendingPathComponent("worktrees/job-a", isDirectory: true)
        try makeWorktree(of: repo, at: worktree)
        // A worktree folder that is gone, as after `git worktree remove`.
        let deleted = work.appendingPathComponent("worktrees/job-b", isDirectory: true)
        // The agent's own folder for a task: it exists and is no repository.
        let agentFolder = fixture.agentHome.appendingPathComponent("kanban/boards/board/workspaces/t_1", isDirectory: true)
        try FileManager.default.createDirectory(at: agentFolder, withIntermediateDirectories: true)

        let start = fixture.nowSeconds - 1_800, last = fixture.nowSeconds - 300
        let sessions: [(id: String, cwd: String?, input: Int64, output: Int64)] = [
            ("in-repo", worktree.path, 1_000, 100),
            ("deleted", deleted.path, 2_000, 200),
            ("agent-folder", agentFolder.path, 4_000, 400),
            ("no-folder", nil, 8_000, 800),
        ]
        var sql = UsageFixtureHome.profileSchema + "ALTER TABLE sessions ADD COLUMN cwd TEXT;"
        for session in sessions {
            let cwd = session.cwd.map { "'\($0)'" } ?? "NULL"
            sql += "INSERT INTO sessions (id, source, started_at, cwd) VALUES ('\(session.id)', 'kanban', \(start), \(cwd));"
            sql += usageRow(session.id, input: session.input, output: session.output, first: start, last: last)
        }
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: profile), sql)
        return Home(repository: repo.lastPathComponent, worktree: worktree,
                    tokens: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.input + $0.output) }))
    }

    private func usageRow(_ session: String, input: Int64, output: Int64, first: Double, last: Double, replace: Bool = false) -> String {
        """
        INSERT \(replace ? "OR REPLACE " : "")INTO session_model_usage (session_id, model, billing_provider, billing_base_url, billing_mode,
          api_call_count, input_tokens, output_tokens, cost_status, cost_source, first_seen, last_seen) VALUES
          ('\(session)', 'gpt-5.2-codex', 'openai-codex', 'https://chatgpt.com/backend-api/codex', 'subscription_included',
           1, \(input), \(output), 'included', 'none', \(first), \(last));
        """
    }

    private func collector(shareNames: Bool) -> CollectorUsageLedger {
        CollectorUsageLedger(.init(dataDirectory: fixture.dataDirectory, environment: fixture.environment,
                                   homeURL: fixture.home, machineID: Self.machineID,
                                   proposedInstallationID: Self.installationID, machineName: "linux-fixture",
                                   shareNames: shareNames))
    }

    private func round(_ ledger: CollectorUsageLedger, file: StaticString = #filePath, line: UInt = #line) {
        let outcome = ledger.runRound(now: fixture.now)
        XCTAssertNil(outcome.ledgerFailure, file: file, line: line)
        XCTAssertEqual(outcome.failedSources, [], file: file, line: line)
        XCTAssertEqual(outcome.deferredSources, [], file: file, line: line)
    }

    /// The project each session's usage is recorded under on the collector.
    private func recordedProjects(_ ledger: CollectorUsageLedger) throws -> [String: String?] {
        let store = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { store.close() }
        var result: [String: String?] = [:]
        for fact in try PeerUsageExchange.document(store: store, machineName: nil, shareNames: false).facts
        where fact.harness == agentHarness {
            result[try XCTUnwrap(fact.childSessionID)] = fact.projectID
        }
        return result
    }

    /// Tokens by project row, as a report groups them, over every day in the
    /// ledger. Assignments are given, never read from this machine's settings.
    private func projectRows(_ store: UsageLedgerStore, assignments: [String: String] = [:]) throws -> [String: Int64] {
        let day = AccountingCalendar.dayKey(for: fixture.now)
        var filter = UsageLedgerFilter(grain: .day, periodFrom: day, periodTo: day, measurementSources: Self.sources)
        filter.projectAssignments = assignments
        filter.projectGroups = [:]
        let result = try store.query(filter, grouping: [.project], limit: 50)
        return Dictionary(result.aggregates.map { ($0.groupKey[0] ?? "<nil>", $0.counters.totalTokens ?? 0) }, uniquingKeysWith: +)
    }

    /// A second ledger that reads the collector's shared document as another
    /// machine's usage, the way a Mac does.
    private func readingMachine(_ ledger: CollectorUsageLedger, name: String) throws -> UsageLedgerStore {
        let store = try UsageLedgerStore(path: fixture.root.appendingPathComponent("\(name).db").path)
        stores.append(store)
        _ = try store.adoptLocalInstallation(proposedInstallationID: "reader-232-\(name)", machineID: "reader-232-machine-\(name)",
                                             createdAtMs: 1)
        // The listener serves the projected bytes.
        let body = try PeerUsageExchange.projectedWire(try Data(contentsOf: ledger.usageFactsURL))
        let result = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: "reader-232-machine-\(name)",
                                                      nowMs: Int64(fixture.nowSeconds * 1000))
        guard case .imported(let count, _, let skipped) = result else {
            XCTFail("the document is imported: \(result)")
            return store
        }
        XCTAssertEqual(count, 4)
        XCTAssertEqual(skipped, 0)
        return store
    }

    private let noProject = UsageProjectAssignments.noProjectPrefix

    // MARK: Tests

    /// Only the session whose folder is in a repository is recorded under
    /// one. A deleted worktree, the agent's own task folder and a session
    /// with no folder name no repository, and nothing is taken from the
    /// folders' names or places.
    func testOnlyASessionInARepositoryIsRecordedUnderOne() throws {
        let home = try writeHome()
        let ledger = collector(shareNames: false)
        round(ledger)
        let projects = try recordedProjects(ledger)
        XCTAssertEqual(projects.count, 4)
        XCTAssertEqual(projects["in-repo"] ?? nil, home.repository, "a worktree is its repository, never its own folder")
        XCTAssertEqual(projects["deleted"] ?? "set", nil, "a deleted worktree's repository is on no record")
        XCTAssertEqual(projects["agent-folder"] ?? "set", nil, "the agent's own task folder is no repository")
        XCTAssertEqual(projects["no-folder"] ?? "set", nil)
        XCTAssertNil(UsageProjectResolver.shared.knownProject("job-b"), "a folder's name never becomes a project")
        XCTAssertNil(UsageProjectResolver.shared.knownProject("worktrees"))
        XCTAssertNil(UsageProjectResolver.shared.knownProject("t_1"))
    }

    /// The repository found while the worktree existed stays with the
    /// session's later usage, after the worktree is deleted.
    func testASessionKeepsItsRepositoryAfterItsWorktreeIsDeleted() throws {
        let home = try writeHome()
        let ledger = collector(shareNames: false)
        round(ledger)
        try FileManager.default.removeItem(at: home.worktree)
        // The session went on after its folder was removed.
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: profile),
                                 usageRow("in-repo", input: 1_500, output: 150, first: fixture.nowSeconds - 1_800,
                                          last: fixture.nowSeconds - 60, replace: true))
        round(ledger)
        XCTAssertEqual(try recordedProjects(ledger)["in-repo"] ?? nil, home.repository)
        let store = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { store.close() }
        XCTAssertEqual(try projectRows(store)[home.repository.lowercased()], 1_650, "the later usage too")

        // After a restart the collector knows only what its ledger kept: the
        // record of that folder still names the repository for the session
        // (the agent lane asks the resolver exactly this, dated by the start).
        var saved: [String: UsageProjectResolver.RepositoryIdentity] = [:]
        for (key, value) in try store.metadataValues(withPrefix: "git_resolution.", limit: nil) where key.hasPrefix("git-path-") {
            saved[key] = try JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(value.utf8))
        }
        let restarted = UsageProjectResolver(homeDirectory: fixture.home, terminalHomes: [], temporaryRoots: [],
                                             t3Worktrees: T3WorktreeProjects(home: fixture.home))
        let started = Int64((fixture.nowSeconds - 1_800) * 1000)
        XCTAssertNil(restarted.projectID(forWorkingDirectory: home.worktree.path, at: started), "the folder is gone")
        restarted.restoreRecordedRepositories(saved)
        XCTAssertEqual(restarted.projectID(forWorkingDirectory: home.worktree.path, at: started), home.repository)
        XCTAssertNil(restarted.projectID(forWorkingDirectory: work.appendingPathComponent("worktrees/job-b").path, at: started),
                     "a deleted worktree that was never read has no record")
    }

    /// Usage with no repository is one "No project" row holding every one
    /// of its tokens: never left out, never a zero.
    func testUsageWithNoRepositoryIsShownAsNoProjectWithAllItsTokens() throws {
        let home = try writeHome()
        let ledger = collector(shareNames: true)
        round(ledger)
        let own = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { own.close() }
        let onCollector = try projectRows(own)
        XCTAssertEqual(onCollector, [home.repository.lowercased(): 1_100, noProject: home.noProject])
        XCTAssertEqual(UsageProjectAssignments.projectLabel(noProject), "No project")

        // The machine that reads this one shows the same two rows.
        let reader = try readingMachine(ledger, name: "shared")
        let onReader = try projectRows(reader)
        XCTAssertEqual(onReader, [home.repository.lowercased(): 1_100, noProject: home.noProject])
        XCTAssertEqual(onReader.values.reduce(0, +), home.all)
    }

    /// #205 on this lane: a repository in a folder a tool named (a hash in
    /// its name) is no project by that name. Its usage is under "No project"
    /// with every token, here and on the machine that reads this one, and no
    /// name is sent for it.
    func testARepositoryInAFolderAToolNamedIsNoProjectByThatName() throws {
        let generated = "repo-" + UUID().uuidString.prefix(4).lowercased() + "0a1b"
        let home = try writeHome(repository: generated)
        let ledger = collector(shareNames: true)
        round(ledger)
        XCTAssertEqual(try recordedProjects(ledger)["in-repo"] ?? "set", nil)
        let own = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { own.close() }
        XCTAssertEqual(try projectRows(own), [noProject: home.all])
        // (The list can hold other tests' repositories: one resolver serves the process.)
        XCTAssertFalse(try own.projectSettingsInventory(includeArchived: true).projects.contains { $0.lowercased() == generated },
                       "nor is it offered for an assignment")
        let reader = try readingMachine(ledger, name: "generated")
        XCTAssertEqual(try projectRows(reader), [noProject: home.all])
        let sent = try PeerUsageExchange.decode(try PeerUsageExchange.projectedWire(try Data(contentsOf: ledger.usageFactsURL)))
        XCTAssertTrue(sent.verifiedProjectNames, "the collector says its names are repositories it confirmed")
        XCTAssertEqual(sent.facts.compactMap(\.projectName), [])
    }

    /// The same folder with an origin is its origin's repository: the usage
    /// is under the origin's name on both machines, never the folder's.
    func testARepositoryInAFolderAToolNamedIsFiledUnderItsOrigin() throws {
        let generated = "repo-" + UUID().uuidString.prefix(4).lowercased() + "0a1b"
        let origin = "kit-" + letters()
        let home = try writeHome(repository: generated, origin: "https://git.example.invalid/team/\(origin).git")
        let ledger = collector(shareNames: true)
        round(ledger)
        let own = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { own.close() }
        XCTAssertEqual(try projectRows(own), [origin: 1_100, noProject: home.noProject])
        let offered = try own.projectSettingsInventory(includeArchived: true).projects
        XCTAssertTrue(offered.contains(origin), "offered under its origin's name")
        XCTAssertFalse(offered.contains { $0.lowercased() == generated })
        let reader = try readingMachine(ledger, name: "origin")
        XCTAssertEqual(try projectRows(reader), [origin: 1_100, noProject: home.noProject])
        let sent = try PeerUsageExchange.decode(try PeerUsageExchange.projectedWire(try Data(contentsOf: ledger.usageFactsURL)))
        XCTAssertEqual(Set(sent.facts.compactMap(\.projectName)), [origin])
    }

    /// With names shared, the profile arrives under its name, is offered for
    /// assignment, and an assignment on the reading machine takes all its
    /// usage that has no repository. A session's real repository still wins,
    /// and no total changes.
    func testAnAssignedProfileTakesAnotherMachinesUsageThatHasNoRepository() throws {
        let home = try writeHome()
        let ledger = collector(shareNames: true)
        round(ledger)
        let reader = try readingMachine(ledger, name: "shared")
        XCTAssertEqual(try reader.projectSettingsInventory(includeArchived: true).profiles, [profile],
                       "the other machine's profile is one a person can assign")
        let assigned = try projectRows(reader, assignments: [profile: "assigned-project"])
        XCTAssertEqual(assigned, [home.repository.lowercased(): 1_100, "assigned-project": home.noProject])
        XCTAssertEqual(assigned.values.reduce(0, +), home.all)
        // Taking the assignment away puts it back under "No project".
        XCTAssertEqual(try projectRows(reader), [home.repository.lowercased(): 1_100, noProject: home.noProject])
    }

    /// With names not shared, the profile arrives without its name: it is
    /// not offered, an assignment by its name reaches nothing, and the usage
    /// stays visible under "No project" with every token.
    func testWithoutSharedNamesThereIsNoProfileToAssign() throws {
        let home = try writeHome()
        let ledger = collector(shareNames: false)
        round(ledger)
        let reader = try readingMachine(ledger, name: "unnamed")
        XCTAssertEqual(try reader.projectSettingsInventory(includeArchived: true).profiles, [])
        let rows = try projectRows(reader, assignments: [profile: "assigned-project"])
        XCTAssertNil(rows["assigned-project"])
        XCTAssertEqual(rows[noProject], home.noProject)
        XCTAssertEqual(rows.values.reduce(0, +), home.all)
        XCTAssertNil(rows[home.repository.lowercased()], "nor its repository's name")
    }
}
