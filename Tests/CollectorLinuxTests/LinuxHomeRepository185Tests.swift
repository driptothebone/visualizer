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
}
