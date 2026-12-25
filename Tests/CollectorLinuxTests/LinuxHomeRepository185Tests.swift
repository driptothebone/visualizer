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
        // #200: added an hour ago.
        for file in [admin.appendingPathComponent("commondir"), admin.appendingPathComponent("gitdir"),
                     worktree.appendingPathComponent(".git")] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: file.path)
        }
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

    /// #195's rewrites of saved usage look records up on their own path: the
    /// same records answer there, and the same ones do not.
    func testARewriteOfSavedUsageFollowsTheSameRule() throws {
        let notes = try folder("scratch/notes").path
        let old = try releaseRecords([notes, home.path])
        let worktree = try addWorktree("worktrees/dotfiles-feature")
        let paths = [worktree.folder.path, worktree.folder.path + "/src"]
        let live = reopened(old)
        assertAnswers(live, paths)
        let records = try saved(live)
        try remove(worktree)
        try FileManager.default.removeItem(atPath: notes)
        let later = reopened(records)
        // #200: a session seen there after the worktree was added and
        // before the walk that saved its record.
        let now = Int64(Date().timeIntervalSince1970 * 1000) - 60_000
        for path in paths {
            XCTAssertEqual(later.durableProjectID(forWorkingDirectory: path, seenAt: now), "alex", path)
            XCTAssertEqual(later.recordedRepository(forFolder: path), "alex", path)
            XCTAssertEqual(later.recordedRepository(forFolder: path + "/"), "alex", path)
        }
        for path in [notes, notes + "/", home.path, home.path + "/"] {
            XCTAssertNil(later.durableProjectID(forWorkingDirectory: path, seenAt: now), path)
            XCTAssertNil(later.recordedRepository(forFolder: path), path)
        }
        // Hermes's recorded root: never home, else its folder name.
        XCTAssertNil(later.durableProjectID(forRecordedRepositoryRoot: home.path, seenAt: now))
        XCTAssertNil(later.durableProjectID(forRecordedRepositoryRoot: nil, seenAt: now))
        XCTAssertEqual(later.durableProjectID(forRecordedRepositoryRoot: root.appendingPathComponent("gone/tool").path, seenAt: now), "tool")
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

    /// Nothing left tells them apart: recorded by the release beside a plain
    /// folder and removed through Git before the update. No guess is made.
    func testAReleaseRecordNothingExplainsGivesNoProject() throws {
        let notes = try folder("scratch/notes").path
        let worktree = try addWorktree("worktrees/dotfiles-feature")
        let old = try releaseRecords([worktree.folder.path, notes])
        try remove(worktree)
        try FileManager.default.removeItem(atPath: notes)
        assertNoProject(reopened(old), [worktree.folder.path, notes])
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

    /// The saved form of every other record carries no #185 marker (#200
    /// adds that a plain checkout's path names its repository, and when a
    /// walk last found it).
    func testOnlyRecordsOfTheHomeRepositoryCarryTheirSource() throws {
        let app = try folder("code/app")
        try makeRepository(app)
        let resolver = resolver()
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: app.path), "app")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for identity in resolver.recordedRepositories.values {
            let text = String(decoding: try encoder.encode(identity), as: UTF8.self)
            let seen = try XCTUnwrap(identity.seenMs)
            XCTAssertEqual(text, "{\"commonDirectoryID\":\"\(identity.commonDirectoryID)\",\"name\":\"app\",\"ownCheckout\":true,\"scratch\":false,\"seenMs\":\(seen)}")
        }
    }

    /// What the restore works out is written back to the ledger. The shared
    /// resolver is the one a ledger restores into; only the opaque identity
    /// of this account's home is used, and nothing on disk is read for it.
    func testTheLedgerSavesWhereARecordCameFrom() throws {
        let path = root.appendingPathComponent("usage-ledger.db").path
        let common = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.appendingPathComponent(".git")
        let id = ReadOnlyPseudonym.make("git-common", raw: common.resolvingSymlinksInPath().path)
        let key = "git-path-home-worktree-fixture-\(UUID().uuidString)"
        let store = try UsageLedgerStore(path: path)
        try store.writeMetadata(key: "git_resolution." + key, value: "{\"commonDirectoryID\":\"\(id)\",\"name\":\"alex\"}")
        store.close()
        let updated = try UsageLedgerStore(path: path)
        defer { updated.close() }
        _ = try updated.inTransaction { try updated.applyFactsInOpenTransaction([]) }
        XCTAssertEqual(try updated.metadataValue(forKey: "git_resolution." + key),
                       "{\"commonDirectoryID\":\"\(id)\",\"name\":\"alex\",\"ownMarker\":true}")
    }

    /// #195: Git's list of home's worktrees names a path, not what is there.
    /// Home's repository listed a worktree at a path where another
    /// repository's worktree was later seen by a walk: restoring the records
    /// does not replace that walk's record with home's repository.
    func testGitsListDoesNotReplaceAWalksRecordOfAnotherRepository() throws {
        let worktree = try addWorktree("worktrees/feature")
        let other = root.appendingPathComponent("x-repo", isDirectory: true)
        try makeRepository(other)
        let admin = other.appendingPathComponent(".git/worktrees/feature", isDirectory: true)
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("gitdir: \(admin.path)\n".utf8).write(to: worktree.folder.appendingPathComponent(".git"))
        try Data("\(worktree.folder.path)/.git\n".utf8).write(to: admin.appendingPathComponent("gitdir"))
        for file in [admin.appendingPathComponent("commondir"), admin.appendingPathComponent("gitdir"),
                     worktree.folder.appendingPathComponent(".git")] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: file.path)
        }
        let walked = resolver()
        XCTAssertEqual(walked.projectID(forWorkingDirectory: worktree.folder.path), "x-repo")
        var records = try saved(walked)
        // A release's records beside it, of home itself among them.
        for (key, value) in try releaseRecords([try folder("scratch/notes").path]) where records[key] == nil { records[key] = value }
        try FileManager.default.removeItem(at: worktree.folder)
        let reopened = reopened(records)
        XCTAssertEqual(reopened.recordedRepository(forFolder: worktree.folder.path), "x-repo")
        XCTAssertEqual(reopened.durableProjectID(forWorkingDirectory: worktree.folder.path,
                                                  seenAt: Int64(Date().timeIntervalSince1970 * 1000) - 60_000), "x-repo")
    }
}
