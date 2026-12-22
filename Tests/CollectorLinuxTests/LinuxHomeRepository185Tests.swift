@testable import ClaudeVisualizerCore
import Foundation
import XCTest

/// #185: a home folder that is itself a Git repository (tracked dotfiles, say)
/// was the project of every folder under it without a repository of its own.
/// The walk to a repository now stops at the home folder. The same cases run
/// on the Mac in `Tests/RegressionTests/HomeRepository185Tests.swift`.
///
/// `alex` is a synthetic home folder in this test's own folder; no real home
/// folder is read or written.
final class LinuxHomeRepository185Tests: XCTestCase {
    private var root: URL!
    private var home: URL!

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
        home = root.appendingPathComponent("homes/alex", isDirectory: true)
        try makeRepository(home)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        home = nil
    }

    private func makeRepository(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
    }

    private func folder(_ path: String) throws -> URL {
        let url = home.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func resolver(home: URL? = nil) -> UsageProjectResolver {
        let home = home ?? self.home!
        return UsageProjectResolver(homeDirectory: home, terminalHomes: [], temporaryRoots: [], skippedRoots: [],
                                    t3Worktrees: T3WorktreeProjects(home: home))
    }

    func testAPlainFolderUnderATrackedHomeHasNoProject() throws {
        let notes = try folder("scratch/notes")
        let resolver = resolver()
        XCTAssertNil(resolver.projectID(forWorkingDirectory: notes.path))
        XCTAssertNil(resolver.projectID(forSessionDirectory: notes.path))
        XCTAssertNil(resolver.projectID(forSessionDirectory: notes.path + "/gone"), "a folder that no longer exists")
        XCTAssertNil(resolver.repositoryIdentity(forWorkingDirectory: notes.path))
        XCTAssertNil(resolver.knownProject("alex"), "the home repository is never registered")
        XCTAssertTrue(resolver.recordedRepositories.isEmpty)
    }

    func testTheHomeFolderItselfHasNoProject() {
        let resolver = resolver()
        XCTAssertNil(resolver.projectID(forWorkingDirectory: home.path))
        XCTAssertNil(resolver.projectID(forWorkingDirectory: home.path + "/"))
        XCTAssertNil(resolver.projectID(forRecordedRepositoryRoot: home.path), "Hermes records it as the root of a folder under it")
        XCTAssertNil(resolver.knownProject("alex"))
    }

    func testARepositoryUnderATrackedHomeKeepsItsProject() throws {
        let app = try folder("code/app")
        try makeRepository(app)
        let source = try folder("code/app/src")
        let worktree = try folder("worktrees/feature")
        let admin = try folder("code/app/.git/worktrees/feature")
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("gitdir: \(admin.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        let resolver = resolver()
        for path in [app, source, worktree] {
            XCTAssertEqual(resolver.projectID(forWorkingDirectory: path.path), "app")
        }
        XCTAssertEqual(resolver.projectID(forRecordedRepositoryRoot: app.path), "app")
    }

    func testARepositoryOutsideHomeKeepsItsProject() throws {
        let other = root.appendingPathComponent("srv/other", isDirectory: true)
        try makeRepository(other)
        XCTAssertEqual(resolver().projectID(forWorkingDirectory: other.path), "other")
    }

    /// The home folder reached through a symlink, from either side.
    func testAnotherSpellingOfHomeIsStillHome() throws {
        let notes = try folder("scratch/notes")
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root.appendingPathComponent("homes"))
        XCTAssertNil(resolver().projectID(forWorkingDirectory: alias.path + "/alex/scratch/notes"))
        XCTAssertNil(resolver().projectID(forRecordedRepositoryRoot: alias.path + "/alex"))
        XCTAssertNil(resolver(home: alias.appendingPathComponent("alex")).projectID(forWorkingDirectory: notes.path))
    }

    /// An older build recorded the home repository for plain folders under
    /// home and the ledger restores those records; they no longer answer.
    func testARecordFromAnOlderBuildNoLongerAnswers() throws {
        let notes = try folder("scratch/notes")
        // A resolver with another home walks into this one, as every build did.
        let older = resolver(home: root.appendingPathComponent("homes/other"))
        XCTAssertEqual(older.projectID(forWorkingDirectory: notes.path), "alex")
        let resolver = resolver()
        resolver.restoreRecordedRepositories(older.recordedRepositories)
        XCTAssertNil(resolver.projectID(forWorkingDirectory: notes.path))
        XCTAssertNil(resolver.projectID(forSessionDirectory: notes.path))
        XCTAssertNil(resolver.repositoryIdentity(forWorkingDirectory: notes.path))
    }

    /// The older record is refused under any spelling of the home folder.
    func testARecordFromAnOlderBuildNoLongerAnswersUnderAnotherSpelling() throws {
        let notes = try folder("scratch/notes")
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root.appendingPathComponent("homes"))
        let older = resolver(home: root.appendingPathComponent("homes/other"))
        XCTAssertEqual(older.projectID(forWorkingDirectory: notes.path), "alex")
        try FileManager.default.removeItem(at: notes)
        for spelling in [home!, alias.appendingPathComponent("alex")] {
            let resolver = resolver(home: spelling)
            resolver.restoreRecordedRepositories(older.recordedRepositories)
            for path in [notes.path, alias.path + "/alex/scratch/notes"] {
                XCTAssertNil(resolver.projectID(forWorkingDirectory: path), path)
                XCTAssertNil(resolver.repositoryIdentity(forWorkingDirectory: path), path)
            }
        }
    }

    /// Review 1: a linked worktree of the home repository, outside home, is a
    /// real checkout of it. Its saved record still answers once the worktree
    /// is removed, as for any other repository's worktree.
    func testARemovedWorktreeOfTheHomeRepositoryOutsideHomeKeepsItsRecord() throws {
        let worktree = root.appendingPathComponent("srv/dotfiles-feature", isDirectory: true)
        let admin = try folder(".git/worktrees/dotfiles-feature")
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("gitdir: \(admin.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        let source = worktree.appendingPathComponent("src")
        let saved = resolver()
        XCTAssertEqual(saved.projectID(forWorkingDirectory: worktree.path), "alex", "the live worktree")
        XCTAssertEqual(saved.projectID(forWorkingDirectory: source.path), "alex", "the live worktree")
        let identity = saved.repositoryIdentity(forWorkingDirectory: source.path)
        XCTAssertNotNil(identity)
        // `git worktree remove`: the checkout and its admin folder are gone.
        try FileManager.default.removeItem(at: worktree)
        try FileManager.default.removeItem(at: admin)
        let reopened = resolver()
        reopened.restoreRecordedRepositories(saved.recordedRepositories)
        for path in [worktree.path, source.path] {
            XCTAssertEqual(reopened.projectID(forWorkingDirectory: path), "alex", path)
            XCTAssertEqual(reopened.projectID(forSessionDirectory: path), "alex", path)
            XCTAssertEqual(reopened.repositoryIdentity(forWorkingDirectory: path), identity, path)
        }
        // A plain folder under home still has no project beside it.
        let notes = try folder("scratch/notes")
        XCTAssertNil(reopened.projectID(forWorkingDirectory: notes.path))
        XCTAssertNil(reopened.projectID(forWorkingDirectory: home.path))
    }

    // MARK: Linked worktrees of the home repository inside home

    /// `git worktree add`: the checkout's `.git` file and Git's admin folder,
    /// with `common` (the home repository's Git directory) on the other end.
    @discardableResult
    private func addWorktree(_ path: String, common: URL? = nil) throws -> (folder: URL, admin: URL) {
        let worktree = try folder(path)
        let common = common ?? home.appendingPathComponent(".git")
        let admin = common.appendingPathComponent("worktrees/\(worktree.lastPathComponent)", isDirectory: true)
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("\(worktree.path)/.git\n".utf8).write(to: admin.appendingPathComponent("gitdir"))
        try Data("gitdir: \(admin.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("src"), withIntermediateDirectories: true)
        return (worktree, admin)
    }

    private func remove(_ worktree: (folder: URL, admin: URL)) throws {
        try FileManager.default.removeItem(at: worktree.folder)
        try FileManager.default.removeItem(at: worktree.admin)
    }

    /// Records as the release saved them: every walk went on into home, and
    /// nothing says where a record came from. Through JSON, as in the ledger.
    private func releaseRecords(_ paths: [String]) throws -> [String: UsageProjectResolver.RepositoryIdentity] {
        let release = resolver(home: root.appendingPathComponent("homes/other"))
        for path in paths { XCTAssertEqual(release.projectID(forWorkingDirectory: path), "alex", path) }
        return try saved(release)
    }

    private func saved(_ resolver: UsageProjectResolver) throws -> [String: UsageProjectResolver.RepositoryIdentity] {
        try JSONDecoder().decode([String: UsageProjectResolver.RepositoryIdentity].self,
                                 from: JSONEncoder().encode(resolver.recordedRepositories))
    }

    private func reopened(_ records: [String: UsageProjectResolver.RepositoryIdentity]) -> UsageProjectResolver {
        let resolver = resolver()
        resolver.restoreRecordedRepositories(records)
        return resolver
    }

    private func assertAnswers(_ resolver: UsageProjectResolver, _ paths: [String], line: UInt = #line) {
        for path in paths {
            XCTAssertEqual(resolver.projectID(forWorkingDirectory: path), "alex", path, line: line)
            XCTAssertEqual(resolver.projectID(forSessionDirectory: path), "alex", path, line: line)
            XCTAssertNotNil(resolver.repositoryIdentity(forWorkingDirectory: path), path, line: line)
        }
    }

    private func assertNoProject(_ resolver: UsageProjectResolver, _ paths: [String], line: UInt = #line) {
        for path in paths {
            XCTAssertNil(resolver.projectID(forWorkingDirectory: path), path, line: line)
            XCTAssertNil(resolver.projectID(forSessionDirectory: path), path, line: line)
            XCTAssertNil(resolver.repositoryIdentity(forWorkingDirectory: path), path, line: line)
        }
    }

    /// Seen by this build while it existed: the record knows its source, also
    /// beside an inherited record from the release.
    func testARemovedWorktreeInsideHomeKeepsTheRecordOfThisBuild() throws {
        let notes = try folder("scratch/notes").path
        let old = try releaseRecords([notes])
        let worktree = try addWorktree("worktrees/dotfiles-feature")
        let paths = [worktree.folder.path, worktree.folder.path + "/src"]
        let live = reopened(old)
        assertAnswers(live, paths)
        let records = try saved(live)
        try remove(worktree)
        let later = reopened(records)
        assertAnswers(later, paths)
        assertNoProject(later, [notes, home.path])
    }

    /// Review 2: recorded by the release, removed before the update. No
    /// record of the home folder itself: no walk ever ended there, so every
    /// record of its repository came from a worktree's own `.git` file.
    func testAReleaseRecordOfAWorktreeInsideHomeAnswersAfterRemoval() throws {
        let worktree = try addWorktree("worktrees/dotfiles-feature")
        let paths = [worktree.folder.path, worktree.folder.path + "/src"]
        let old = try releaseRecords(paths)
        try remove(worktree)
        let updated = reopened(old)
        assertAnswers(updated, paths)
        // Decided once: an inherited record restored later changes nothing.
        let decided = try saved(updated)
        let later = reopened(decided)
        later.restoreRecordedRepositories(try releaseRecords([try folder("scratch/notes").path]))
        later.restoreRecordedRepositories(old)
        assertAnswers(later, paths)
        assertNoProject(later, [home.path + "/scratch/notes", home.path])
    }

    /// Recorded by the release beside a plain folder, still there at the
    /// update and removed later without being used again: Git's own list of
    /// worktrees tells the two apart at the update.
    func testAWorktreeInsideHomeThatOutlivesTheUpdateAnswersAfterRemoval() throws {
        let notes = try folder("scratch/notes").path
        let worktree = try addWorktree("worktrees/dotfiles-feature")
        let paths = [worktree.folder.path, worktree.folder.path + "/src"]
        let old = try releaseRecords(paths + [notes])
        let updated = reopened(old)
        let records = try saved(updated)
        try remove(worktree)
        try FileManager.default.removeItem(atPath: notes)
        let later = reopened(records)
        assertAnswers(later, paths)
        assertNoProject(later, [notes, home.path])
    }

    /// Deleted by hand, so Git still lists it, also with a relative path.
    func testAWorktreeInsideHomeDeletedWithoutGitAnswers() throws {
        let notes = try folder("scratch/notes").path
        let worktree = try addWorktree("worktrees/dotfiles-feature")
        try Data("../../../worktrees/dotfiles-feature/.git\n".utf8).write(to: worktree.admin.appendingPathComponent("gitdir"))
        let source = worktree.folder.path + "/src"
        let old = try releaseRecords([source, notes])
        try FileManager.default.removeItem(at: worktree.folder)
        let updated = reopened(old)
        assertAnswers(updated, [source])
        assertNoProject(updated, [notes])
    }

    /// Nothing left tells them apart from the folder alone: recorded by the
    /// release beside a plain folder, and removed through Git before the
    /// update. Without a session's branch no guess is made.
    func testAReleaseRecordNothingExplainsGivesNoProject() throws {
        let notes = try folder("scratch/notes").path
        let worktree = try addWorktree("worktrees/dotfiles-feature")
        let old = try releaseRecords([worktree.folder.path, notes])
        try remove(worktree)
        try FileManager.default.removeItem(atPath: notes)
        let updated = reopened(old)
        assertNoProject(updated, [worktree.folder.path, notes])
        XCTAssertNil(updated.projectID(forSessionDirectory: worktree.folder.path, branch: nil))
        XCTAssertNil(updated.projectID(forSessionDirectory: worktree.folder.path, branch: SessionBranch(name: "feature", atMs: 1_000)),
                     "home has no branch log")
    }

    // MARK: Decided by the session's branch (review 3)

    private func git(_ arguments: String...) throws { try git(arguments) }

    private func git(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", home.path, "-c", "user.name=alex", "-c", "user.email=alex@example.invalid"] + arguments
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": home.path,
                               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw XCTSkip("git \(arguments.first ?? "") is not usable here") }
    }

    /// The review's case with real Git: a plain folder and a linked worktree
    /// in home, both recorded by the release, the worktree removed with
    /// `git worktree remove` before the update.
    func testTheSessionsBranchDecidesARemovedWorktreeWithRealGit() throws {
        try FileManager.default.removeItem(at: home.appendingPathComponent(".git"))
        try git("init", "-q", "-b", "main", ".")
        try git("commit", "-q", "--allow-empty", "-m", "start")
        let notes = try folder("scratch/notes").path
        let worktree = home.path + "/worktrees/feature", detached = home.path + "/worktrees/detached"
        try git("worktree", "add", "-q", "-b", "feature", worktree)
        try git("worktree", "add", "-q", "--detach", detached)
        let old = try releaseRecords([worktree, detached, notes])
        try git("worktree", "remove", worktree)
        try git("worktree", "remove", detached)
        try FileManager.default.removeItem(atPath: notes)

        let updated = reopened(old)
        assertNoProject(updated, [worktree, detached, notes])
        let later = Int64(Date().timeIntervalSince1970 * 1000) + 10 * 60 * 1000
        XCTAssertNil(updated.projectID(forSessionDirectory: notes, branch: SessionBranch(name: "main", atMs: later)),
                     "a plain folder's session names home's own branch")
        XCTAssertNil(updated.projectID(forSessionDirectory: worktree, branch: SessionBranch(name: "feature", atMs: 1_000)),
                     "before the log begins")
        let revision = updated.homeWorktreeRevision
        XCTAssertEqual(updated.projectID(forSessionDirectory: worktree, branch: SessionBranch(name: "feature", atMs: later)), "alex")
        XCTAssertEqual(updated.projectID(forSessionDirectory: detached, branch: SessionBranch(name: nil, atMs: later)), "alex")
        XCTAssertGreaterThan(updated.homeWorktreeRevision, revision, "the ledger saves it")
        // Decided for every lookup, and kept.
        assertAnswers(updated, [worktree, detached])
        let reopened = reopened(try saved(updated))
        assertAnswers(reopened, [worktree, detached])
        assertNoProject(reopened, [notes, home.path])
        XCTAssertFalse(reopened.isUndecidedHomeRecord(worktree))
    }

    private func line(_ seconds: Int, _ what: String, _ old: String = "aaaa", _ new: String = "aaaa") -> String {
        "\(old) \(new) A Name <a@example.invalid> \(seconds) +0100\t\(what)\n"
    }
    private func proves(_ log: HomeBranchLog, _ name: String?, _ seconds: Int64) -> Bool {
        log.provesAnotherWorktree(SessionBranch(name: name, atMs: seconds * 1000)) { ["main", "work", "new-name"].contains($0) }
    }

    func testTheHomeBranchLog() {
        let commit = String(repeating: "a1", count: 20)
        let log = HomeBranchLog(log: line(1_000, "commit (initial): a") + line(5_000, "checkout: moving from main to work")
            + line(9_000, "commit: b: checkout page") + line(20_000, "checkout: moving from work to v1.0")
            + line(30_000, "checkout: moving from \(commit) to main") + line(40_000, "rebase (start): checkout work")
            + line(50_000, "rebase (finish): returning to refs/heads/main")
            + line(60_000, "Branch: renamed refs/heads/main to refs/heads/new-name")
            + line(60_000, "Branch: renamed refs/heads/main to refs/heads/new-name"), head: "ref: refs/heads/new-name\n")
        XCTAssertEqual(log.spans.map(\.place), [.on("main"), .on("work"), .detached, .on("main"), .unknown, .on("main"), .on("new-name")])
        XCTAssertTrue(proves(log, "feature", 2_000))
        XCTAssertFalse(proves(log, "main", 2_000), "home was on it")
        XCTAssertTrue(proves(log, "work", 2_000), "home was not on it yet")
        XCTAssertFalse(proves(log, "main", 5_030), "home had just left it")
        XCTAssertTrue(proves(log, "main", 5_100), "a worktree made for the branch home just left")
        XCTAssertFalse(proves(log, "feature", 999), "before the log")
        XCTAssertTrue(proves(log, nil, 10_000), "detached, while home was on a branch")
        XCTAssertTrue(proves(log, "feature", 25_000), "home was on a tag")
        XCTAssertFalse(proves(log, nil, 25_000), "so was the session")
        XCTAssertFalse(proves(log, nil, 45_000), "home was in a rebase")
        XCTAssertFalse(proves(log, "feature", 45_000), "tools can name a branch in a rebase")
        XCTAssertFalse(proves(log, nil, 1_010), "the log does not reach back the whole margin")
        XCTAssertTrue(proves(log, "main", 70_000), "renamed away")
        let still = HomeBranchLog(log: line(1_000, "clone: from somewhere"), head: "ref: refs/heads/main\n")
        XCTAssertFalse(proves(still, "main", 9_000))
        XCTAssertTrue(proves(still, "feature", 9_000))
        XCTAssertFalse(proves(HomeBranchLog(log: "", head: "ref: refs/heads/main\n"), "feature", 9_000), "no log, no proof")
        XCTAssertFalse(proves(HomeBranchLog(log: line(1_000, "clone: from somewhere"), head: ""), "feature", 9_000), "HEAD is unreadable")
    }

    /// What the log leaves out is never proof.
    func testTheHomeBranchLogWithMovesMissing() {
        let main = "ref: refs/heads/main\n"
        // Git drops old entries of commits nothing leads to any more.
        let dropped = HomeBranchLog(log: line(1_000, "commit: a", "0000", "aaaa") + line(9_000, "commit: b", "bbbb", "cccc"), head: main)
        XCTAssertEqual(dropped.spans.map(\.place), [.unknown, .unknown, .on("main")])
        XCTAssertFalse(proves(dropped, "feature", 5_000), "home can have been on it in between")
        XCTAssertTrue(proves(dropped, "feature", 9_100))
        // A move Git did not log shows at the next one, or in HEAD itself.
        let unlogged = HomeBranchLog(log: line(1_000, "clone: from x") + line(5_000, "checkout: moving from main to work")
            + line(9_000, "checkout: moving from orphan to main"), head: main)
        XCTAssertEqual(unlogged.spans.map(\.place), [.on("main"), .unknown, .on("main")])
        XCTAssertFalse(proves(unlogged, "orphan", 8_000))
        let now = HomeBranchLog(log: line(1_000, "checkout: moving from work to main"), head: "ref: refs/heads/orphan\n")
        XCTAssertFalse(proves(now, "orphan", 9_000))
        // The rebase of a pull, and a log that begins before one.
        let pulled = HomeBranchLog(log: line(1_000, "clone: from x") + line(5_000, "pull --rebase o main (start): checkout abc")
            + line(6_000, "pull --rebase o main (finish): returning to refs/heads/main") + line(7_000, "pull: Fast-forward"), head: main)
        XCTAssertEqual(pulled.spans.map(\.place), [.on("main"), .unknown, .on("main")])
        XCTAssertFalse(proves(pulled, nil, 5_500))
        // `checkout --detach main` logs "to main".
        let detached = HomeBranchLog(log: line(1_000, "checkout: moving from work to main"), head: String(repeating: "a1", count: 20) + "\n")
        XCTAssertFalse(proves(detached, nil, 9_000))
    }

    /// The same with the log this machine's Git writes: wherever home is, a
    /// session there never looks like one in another worktree.
    func testHomesOwnSessionsNeverProveAnotherWorktreeWithRealGit() throws {
        try FileManager.default.removeItem(at: home.appendingPathComponent(".git"))
        let git = home.appendingPathComponent(".git")
        let steps: [[String]] = [
            ["init", "-q", "-b", "main", "."], ["commit", "-q", "--allow-empty", "-m", "one"], ["commit", "-q", "--allow-empty", "-m", "two"],
            ["checkout", "-q", "-b", "work"], ["commit", "-q", "--allow-empty", "-m", "three"], ["checkout", "-q", "-"],
            ["checkout", "-q", "HEAD~1"], ["checkout", "-q", "main"], ["checkout", "-q", "--detach", "main"], ["checkout", "-q", "main"],
            ["rebase", "-q", "--no-ff", "HEAD~1"], ["branch", "-m", "main", "new-name"], ["checkout", "-q", "--orphan", "orphan"],
            ["commit", "-q", "--allow-empty", "-m", "four"], ["symbolic-ref", "HEAD", "refs/heads/work"], ["checkout", "-q", "new-name"],
        ]
        for step in steps {
            try self.git(step)
            let head = try String(contentsOf: git.appendingPathComponent("HEAD"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let name = head.hasPrefix("ref: refs/heads/") ? String(head.dropFirst("ref: refs/heads/".count)) : nil
            guard let log = HomeBranchLog.read(directory: git) else { continue }
            let later = SessionBranch(name: name, atMs: Int64(Date().timeIntervalSince1970 * 1000) + 600_000)
            XCTAssertFalse(log.provesAnotherWorktree(later, isBranch: { _ in true }), step.joined(separator: " "))
        }
        let log = try XCTUnwrap(HomeBranchLog.read(directory: git))
        XCTAssertEqual(log.spans.last?.place, .on("new-name"))
        XCTAssertTrue(log.provesAnotherWorktree(SessionBranch(name: "feature", atMs: Int64(Date().timeIntervalSince1970 * 1000) + 600_000), isBranch: { _ in true }))
    }

    /// What each tool's own lines say about the branch.
    func testTheBranchASessionNames() throws {
        let time = "2026-12-01T10:00:00.000Z", ms: Int64 = 1_796_119_200_000
        XCTAssertEqual(SessionBranch.claude(["gitBranch": "feature", "timestamp": time]), SessionBranch(name: "feature", atMs: ms))
        XCTAssertEqual(SessionBranch.claude(["gitBranch": "HEAD", "timestamp": time]), SessionBranch(name: nil, atMs: ms))
        XCTAssertNil(SessionBranch.claude(["gitBranch": "", "timestamp": time]))
        XCTAssertNil(SessionBranch.claude(["timestamp": time]))
        func meta(_ git: [String: Any]?) -> [String: Any] {
            var payload: [String: Any] = ["id": "s", "cwd": "/srv/x", "timestamp": time]
            payload["git"] = git
            return ["type": "session_meta", "timestamp": time, "payload": payload]
        }
        XCTAssertEqual(SessionBranch.codex(meta(["branch": "feature", "commit_hash": "aa"])), SessionBranch(name: "feature", atMs: ms))
        XCTAssertEqual(SessionBranch.codex(meta(["commit_hash": "aa"])), SessionBranch(name: nil, atMs: ms))
        XCTAssertNil(SessionBranch.codex(meta([:])))
        XCTAssertNil(SessionBranch.codex(meta(nil)))
        // A read resumed after the first line goes back for it.
        let rollout = root.appendingPathComponent("rollout.jsonl")
        var data = try JSONSerialization.data(withJSONObject: meta(["branch": "feature"]))
        data.append(Data("\n{\"type\":\"turn_context\"}\n".utf8))
        try data.write(to: rollout)
        typealias Codex = CLILedgerReader.CodexState
        XCTAssertEqual(Codex.firstLineBranch(rollout.path, cwd: "/srv/x"), SessionBranch(name: "feature", atMs: ms))
        XCTAssertNil(Codex.firstLineBranch(rollout.path, cwd: "/srv/other"), "the session moved to another folder")
        XCTAssertNil(Codex.firstLineBranch(nil, cwd: "/srv/x"))
    }

    /// Review 3, follow-up 2: home stopped being under Git after the start.
    func testAHomeNoLongerUnderGitNamesNoCheckout() throws {
        let worktree = try addWorktree("worktrees/feature")
        let resolver = resolver()
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: worktree.folder.path), "alex")
        try FileManager.default.removeItem(at: home.appendingPathComponent(".git"))
        let answer = resolver.t3WorktreeAnswer(forGoneDirectory: home.path + "/worktrees/gone", in: .init(
            availability: .read, records: [home.path + "/worktrees/gone": .init(projects: 1, checkout: home.path)], readID: 1))
        XCTAssertEqual(answer, .checkoutGone)
    }

    /// Review 3, follow-up 1: the release saw plain folders only through
    /// another spelling of home, so its record of home is under that one.
    /// (Letter case on a Mac; the lookup is by path, so any spelling shows it.)
    func testARecordOfHomeCountsUnderTheSpellingItWasMadeWith() throws {
        let notes = try folder("scratch/notes").path
        let worktree = try addWorktree("worktrees/feature")
        var old = try releaseRecords([notes])
        XCTAssertEqual(old.count, 2, "the folder and home")
        assertNoProject(reopened(old), [notes])
        old.merge(try releaseRecords([worktree.folder.path])) { first, _ in first }
        assertAnswers(reopened(old), [worktree.folder.path])
    }

    /// Review 2, follow-up 1: home's `.git` is a file (`--separate-git-dir`).
    func testAHomeWithASeparateGitDirectory() throws {
        let common = root.appendingPathComponent("elsewhere/dotfiles/.git", isDirectory: true)
        try FileManager.default.createDirectory(at: common, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".git"))
        try Data("gitdir: \(common.path)\n".utf8).write(to: home.appendingPathComponent(".git"))
        let notes = try folder("scratch/notes").path
        let worktree = try addWorktree("worktrees/feature", common: common)
        let release = resolver(home: root.appendingPathComponent("homes/other"))
        for path in [notes, worktree.folder.path] { XCTAssertEqual(release.projectID(forWorkingDirectory: path), "dotfiles") }
        let updated = reopened(try saved(release))
        assertNoProject(updated, [notes, home.path])
        try remove(worktree)
        XCTAssertEqual(reopened(try saved(updated)).projectID(forWorkingDirectory: worktree.folder.path), "dotfiles")
    }

    /// Review 2, follow-up 2: a recorded root under a skipped root is named
    /// from its path alone, and home there is still home.
    func testARecordedRootUnderASkippedRoot() {
        let resolver = UsageProjectResolver(homeDirectory: home, terminalHomes: [], temporaryRoots: [],
                                            skippedRoots: [root.path], t3Worktrees: T3WorktreeProjects(home: home))
        XCTAssertEqual(resolver.projectID(forRecordedRepositoryRoot: root.path + "/far/app"), "app")
        XCTAssertNil(resolver.projectID(forRecordedRepositoryRoot: home.path))
    }

    /// The saved form of every other record does not change.
    func testOnlyRecordsOfTheHomeRepositoryCarryTheirSource() throws {
        let app = try folder("code/app")
        try makeRepository(app)
        let resolver = resolver()
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: app.path), "app")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for identity in resolver.recordedRepositories.values {
            let text = String(decoding: try encoder.encode(identity), as: UTF8.self)
            XCTAssertEqual(text, "{\"commonDirectoryID\":\"\(identity.commonDirectoryID)\",\"name\":\"app\"}")
        }
    }

    /// Where letter case tells folders apart, a folder that only looks like
    /// home is another folder: its repository keeps its records.
    func testAFolderSpelledLikeHomeInAnotherCaseIsNotHome() throws {
        let other = home.deletingLastPathComponent().appendingPathComponent("ALEX", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: other.path) else { throw XCTSkip("this volume ignores letter case") }
        let docs = other.appendingPathComponent("docs", isDirectory: true)
        for folder in [other.appendingPathComponent(".git/objects"), docs] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let first = resolver()
        XCTAssertEqual(first.projectID(forWorkingDirectory: docs.path), "ALEX")
        XCTAssertNil(first.repositoryIdentity(forWorkingDirectory: docs.path)?.ownMarker, "not a worktree of home's repository")
        try FileManager.default.removeItem(at: docs)
        let updated = reopened(first.recordedRepositories)
        XCTAssertEqual(updated.projectID(forWorkingDirectory: docs.path), "ALEX")
        XCTAssertFalse(updated.isUndecidedHomeRecord(docs.path))
    }

    /// What is worked out about a saved record is written back to the ledger.
    /// The shared resolver is the one a ledger restores into: only a path
    /// that does not exist under this account's home is looked up.
    func testTheLedgerSavesWhereARecordCameFrom() throws {
        let path = root.appendingPathComponent("usage-ledger.db").path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let gone = home.appendingPathComponent("visualizer-185-fixture-\(UUID().uuidString)").path
        let id = ReadOnlyPseudonym.make("git-common", raw: home.appendingPathComponent(".git").resolvingSymlinksInPath().path)
        let key = "git_resolution." + ReadOnlyPseudonym.make("git-path", raw: URL(fileURLWithPath: gone).standardizedFileURL.resolvingSymlinksInPath().path)
        let store = try UsageLedgerStore(path: path)
        try store.writeMetadata(key: key, value: "{\"commonDirectoryID\":\"\(id)\",\"name\":\"alex\"}")
        store.close()
        let updated = try UsageLedgerStore(path: path)
        defer { updated.close() }
        XCTAssertEqual(UsageProjectResolver.shared.projectID(forWorkingDirectory: gone), "alex")
        _ = try updated.inTransaction { try updated.applyFactsInOpenTransaction([]) }
        XCTAssertEqual(try updated.metadataValue(forKey: key),
                       "{\"commonDirectoryID\":\"\(id)\",\"name\":\"alex\",\"ownMarker\":true}")
    }
}
