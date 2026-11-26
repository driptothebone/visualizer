import Foundation
import XCTest
@testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #192: the app links its bundled `visualizer` tool into `~/.local/bin` by
/// itself. Every case runs against a temporary home folder and a fake
/// visualizer.app in a temporary folder; nothing here reads or writes the
/// real home.
final class CommandLineToolLinkTests: XCTestCase {
    private var root: URL!
    private var home: URL!
    private var source: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vz192-link-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        source = try makeApp("Applications/visualizer.app")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// `<root>/<path>/Contents/Resources/visualizer-api`, executable, with an
    /// Info.plist naming `identifier` (visualizer's by default; nil writes no
    /// Info.plist at all).
    private func makeApp(_ path: String, identifier: String? = VisualizerLaunchTarget.bundleIdentifier) throws -> URL {
        let app = root.appendingPathComponent(path)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let tool = resources.appendingPathComponent(VisualizerLaunchTarget.bundledExecutableName)
        XCTAssertTrue(FileManager.default.createFile(atPath: tool.path, contents: Data("#!/bin/sh\n".utf8),
                                                    attributes: [.posixPermissions: 0o755]))
        if let identifier {
            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
            XCTAssertTrue(FileManager.default.createFile(
                atPath: app.appendingPathComponent("Contents/Info.plist").path, contents: plist))
        }
        return tool
    }

    private var link: CommandLineToolLink { CommandLineToolLink(home: home, source: source) }
    private var linkPath: String { home.appendingPathComponent(".local/bin/visualizer").path }

    private func destination(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    // MARK: free

    func testAFreePathIsLinkedAtLaunchAndTheFolderIsCreated() {
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".local").path))
        XCTAssertEqual(link.state(), .missing)
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .linked)
        XCTAssertEqual(destination(linkPath), source.path, "the link points at this app's bundled tool")
        XCTAssertEqual(link.state(), .linked)
    }

    // MARK: ours

    func testOurOwnLinkIsLeftAsItIs() throws {
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .linked)
        let before = try FileManager.default.attributesOfItem(atPath: linkPath)[.systemFileNumber] as? Int
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .alreadyLinked)
        XCTAssertEqual(link.install(replacingOtherCopy: true), .alreadyLinked)
        let after = try FileManager.default.attributesOfItem(atPath: linkPath)[.systemFileNumber] as? Int
        XCTAssertEqual(before, after, "an existing link of ours is not recreated")
    }

    // MARK: foreign file

    func testAForeignFileIsNeverReplacedOrRemoved() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data("another program\n".utf8)
        XCTAssertTrue(FileManager.default.createFile(atPath: linkPath, contents: bytes))
        XCTAssertEqual(link.state(), .foreign)
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .leftForeign)
        XCTAssertEqual(link.install(replacingOtherCopy: true), .leftForeign)
        XCTAssertEqual(link.remove(), .leftForeign)
        XCTAssertEqual(FileManager.default.contents(atPath: linkPath), bytes, "the foreign file is untouched")
        XCTAssertNil(destination(linkPath))
    }

    func testAForeignFolderIsLeftAlone() throws {
        try FileManager.default.createDirectory(atPath: linkPath + "/inside", withIntermediateDirectories: true)
        XCTAssertEqual(link.state(), .foreign)
        XCTAssertEqual(link.install(replacingOtherCopy: true), .leftForeign)
        XCTAssertEqual(link.remove(), .leftForeign)
        XCTAssertTrue(FileManager.default.fileExists(atPath: linkPath + "/inside"))
    }

    // MARK: foreign symlink

    func testAForeignSymlinkIsNeverReplacedRemovedOrFollowed() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let other = root.appendingPathComponent("other-tool")
        let bytes = Data("other tool\n".utf8)
        XCTAssertTrue(FileManager.default.createFile(atPath: other.path, contents: bytes,
                                                    attributes: [.posixPermissions: 0o755]))
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: other.path)
        XCTAssertEqual(link.state(), .foreign)
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .leftForeign)
        XCTAssertEqual(link.install(replacingOtherCopy: true), .leftForeign)
        XCTAssertEqual(link.remove(), .leftForeign)
        XCTAssertEqual(destination(linkPath), other.path, "the foreign link still points where it did")
        XCTAssertEqual(FileManager.default.contents(atPath: other.path), bytes, "and its target was not written")
    }

    func testADanglingForeignSymlinkIsStillForeign() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: "/nonexistent/some-tool")
        XCTAssertEqual(link.state(), .foreign)
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .leftForeign)
        XCTAssertEqual(destination(linkPath), "/nonexistent/some-tool")
    }

    // MARK: another copy of visualizer

    func testAnotherWorkingCopyIsKeptAtLaunchAndReplacedOnRequest() throws {
        let other = try makeApp("Downloads/visualizer.app")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: other.path)
        guard case .otherCopy(_, let present) = link.state() else { return XCTFail("another copy's link") }
        XCTAssertTrue(present)
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .keptOtherCopy)
        XCTAssertEqual(destination(linkPath), other.path)
        XCTAssertEqual(link.install(replacingOtherCopy: true), .replacedOtherCopy)
        XCTAssertEqual(destination(linkPath), source.path)
    }

    func testADanglingLinkIntoAnotherCopyIsReplacedAtLaunch() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        // The copy's app still names visualizer, but its tool is gone.
        let gone = try makeApp("Trash/visualizer.app")
        try FileManager.default.removeItem(at: gone)
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: gone.path)
        XCTAssertEqual(link.state().code, "other_copy")
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .replacedOtherCopy)
        XCTAssertEqual(destination(linkPath), source.path)
    }

    // MARK: an app that merely looks like visualizer (#192 review)

    /// A bundle-shaped path is not ownership: only an Info.plist naming
    /// visualizer is. Each destination below has the right path shape and the
    /// wrong (or no provable) identity.
    private func foreignBundleLinks() throws -> [(String, String)] {
        let unrelated = try makeApp("Other/unrelated.app", identifier: "org.example.unrelated")
        let noPlist = try makeApp("Other/noplist.app", identifier: nil)
        let toolGone = try makeApp("Other/toolgone.app", identifier: "org.example.unrelated")
        try FileManager.default.removeItem(at: toolGone)
        let nearMiss = try makeApp("Other/nearmiss.app", identifier: VisualizerLaunchTarget.bundleIdentifier + ".widget")
        let bundleGone = root.appendingPathComponent("Trash/vanished.app/Contents/Resources/visualizer-api")
        return [("a live link into an unrelated app", unrelated.path),
                ("a live link into a bundle with no Info.plist", noPlist.path),
                ("a live link into an app with a near-miss identifier", nearMiss.path),
                ("a dangling link into an unrelated app", toolGone.path),
                ("a dangling link into a bundle that is gone", bundleGone.path)]
    }

    func testALinkIntoAnotherProgramsAppIsNeverReplacedOrRemoved() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        for (label, target) in try foreignBundleLinks() {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(atPath: linkPath)
            try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: target)
            XCTAssertEqual(link.state(), .foreign, label)
            XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .leftForeign, "launch auto-link: \(label)")
            XCTAssertEqual(link.install(replacingOtherCopy: false), .leftForeign, "install at launch: \(label)")
            XCTAssertEqual(link.install(replacingOtherCopy: true), .leftForeign, "install (Reinstall): \(label)")
            XCTAssertEqual(link.remove(), .leftForeign, "remove: \(label)")
            XCTAssertEqual(destination(linkPath), target, "\(label): the link still points where it did")
            if FileManager.default.fileExists(atPath: target) {
                XCTAssertEqual(FileManager.default.contents(atPath: target), Data("#!/bin/sh\n".utf8), "\(label): target intact")
            }
        }
    }

    func testTheCommandsRefuseALinkIntoAnotherProgramsApp() throws {
        try IsolatedDefaults.with("vz192-cli-foreign-app") { defaults in
            let preferences = CommandLineToolPreferences(defaults: defaults)
            let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
            for (label, target) in try foreignBundleLinks() {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(atPath: linkPath)
                try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: target)
                guard case .failure(let refused) = link.reply(to: "cli.install", preferences: preferences, onPath: nil) else {
                    return XCTFail("install refuses: \(label)")
                }
                XCTAssertEqual(refused.code, "cli_path_taken", label)
                guard case .ok(let removed, _) = link.reply(to: "cli.remove", preferences: preferences, onPath: nil) else {
                    return XCTFail("remove answers: \(label)")
                }
                XCTAssertEqual(removed["change"] as? String, "left_foreign", label)
                guard case .ok(let status, _) = link.reply(to: "cli.status", preferences: preferences, onPath: nil) else {
                    return XCTFail("status answers: \(label)")
                }
                XCTAssertEqual(status["state"] as? String, "foreign", label)
                XCTAssertNil(status["otherCopy"] as? String, "\(label): no foreign path is named as visualizer's")
                XCTAssertEqual(destination(linkPath), target, label)
            }
        }
    }

    func testTheRetiredAPILinkIsKeptWhenItPointsIntoAnotherProgramsApp() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        let retired = folder.appendingPathComponent("visualizer-api").path
        for (label, target) in try foreignBundleLinks() {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(atPath: retired)
            try FileManager.default.createSymbolicLink(atPath: retired, withDestinationPath: target)
            XCTAssertFalse(link.removeRetiredLink(), "retired cleanup: \(label)")
            XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .linked, label)
            XCTAssertEqual(destination(retired), target, "\(label): the retired-name link is not ours to remove")
            try? FileManager.default.removeItem(atPath: linkPath)
        }
    }

    func testTheRetiredAPILinkIsRemovedWhenItPointsIntoAnotherVisualizerCopy() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let retired = folder.appendingPathComponent("visualizer-api").path
        let other = try makeApp("Downloads/visualizer.app")
        try FileManager.default.createSymbolicLink(atPath: retired, withDestinationPath: other.path)
        XCTAssertTrue(link.removeRetiredLink(), "an old link into a copy that names visualizer is cleaned up")
        XCTAssertNil(destination(retired))
        // And a dangling one, while that copy's bundle still names visualizer.
        try FileManager.default.removeItem(at: other)
        try FileManager.default.createSymbolicLink(atPath: retired, withDestinationPath: other.path)
        XCTAssertTrue(link.removeRetiredLink())
        XCTAssertNil(destination(retired))
    }

    func testRemovingAnotherVisualizerCopysLinkStillWorks() throws {
        let other = try makeApp("Downloads/visualizer.app")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: other.path)
        XCTAssertEqual(link.remove(), .removed)
        XCTAssertNil(destination(linkPath))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: other.path), "only the link went, never the tool")
    }

    // MARK: removal is remembered

    func testARemovalIsRememberedUntilReinstall() throws {
        try IsolatedDefaults.with("vz192-cli-removed") { defaults in
            let preferences = CommandLineToolPreferences(defaults: defaults)
            XCTAssertEqual(link.ensureAtLaunch(removedByUser: preferences.removedByUser), .linked)

            guard case .ok(let removed, _) = link.reply(to: "cli.remove", preferences: preferences, onPath: nil) else {
                return XCTFail("cli remove answers")
            }
            XCTAssertEqual(removed["change"] as? String, "removed")
            XCTAssertEqual(removed["removedByUser"] as? Bool, true)
            XCTAssertTrue(preferences.removedByUser)
            XCTAssertNil(destination(linkPath))

            // The next launches leave it removed.
            XCTAssertEqual(link.ensureAtLaunch(removedByUser: preferences.removedByUser), .skippedRemovedByUser)
            XCTAssertEqual(link.ensureAtLaunch(removedByUser: preferences.removedByUser), .skippedRemovedByUser)
            XCTAssertEqual(link.state(), .missing)
            guard case .ok(let status, _) = link.reply(to: "cli.status", preferences: preferences, onPath: true) else {
                return XCTFail("cli status answers")
            }
            XCTAssertEqual(status["state"] as? String, "missing")
            XCTAssertEqual(status["removedByUser"] as? Bool, true)

            // Reinstall forgets the removal and links again.
            guard case .ok(let installed, _) = link.reply(to: "cli.install", preferences: preferences, onPath: nil) else {
                return XCTFail("cli install answers")
            }
            XCTAssertEqual(installed["change"] as? String, "linked")
            XCTAssertFalse(preferences.removedByUser)
            XCTAssertEqual(destination(linkPath), source.path)
        }
    }

    func testRemovingKeepsAForeignFileAndInstallRefusesIt() throws {
        try IsolatedDefaults.with("vz192-cli-foreign") { defaults in
            let preferences = CommandLineToolPreferences(defaults: defaults)
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: linkPath, contents: Data("x".utf8)))
            guard case .failure(let refused) = link.reply(to: "cli.install", preferences: preferences, onPath: nil) else {
                return XCTFail("install refuses a taken path")
            }
            XCTAssertEqual(refused.code, "cli_path_taken")
            XCTAssertEqual(refused.exit, .refused)
            guard case .ok(let removed, _) = link.reply(to: "cli.remove", preferences: preferences, onPath: nil) else {
                return XCTFail("remove answers")
            }
            XCTAssertEqual(removed["change"] as? String, "left_foreign")
            XCTAssertEqual(FileManager.default.contents(atPath: linkPath), Data("x".utf8))
        }
    }

    // MARK: never fails the launch

    func testABlockedFolderFailsQuietly() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local"), withIntermediateDirectories: true)
        // `~/.local/bin` is a file: nothing can be linked inside it.
        XCTAssertTrue(FileManager.default.createFile(atPath: home.appendingPathComponent(".local/bin").path, contents: Data()))
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .failed)
    }

    func testABuildWithoutABundledToolChangesNothing() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let retired = folder.appendingPathComponent("visualizer-api").path
        try FileManager.default.createSymbolicLink(atPath: retired, withDestinationPath: source.path)
        let noTool = CommandLineToolLink(home: home, source: root.appendingPathComponent("Xcode/visualizer-api"))
        XCTAssertEqual(noTool.ensureAtLaunch(removedByUser: false), .sourceUnavailable)
        XCTAssertEqual(CommandLineToolLink(home: home, source: nil).ensureAtLaunch(removedByUser: false), .sourceUnavailable)
        XCTAssertNil(destination(linkPath))
        XCTAssertEqual(destination(retired), source.path, "not even the retired link is touched")
    }

    // MARK: the retired visualizer-api link

    func testTheRetiredAPILinkIsRemovedOnlyWhenItIsVisualizers() throws {
        let folder = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let retired = folder.appendingPathComponent("visualizer-api").path
        try FileManager.default.createSymbolicLink(atPath: retired, withDestinationPath: source.path)
        XCTAssertEqual(link.ensureAtLaunch(removedByUser: false), .linked)
        XCTAssertNil(destination(retired), "the old visualizer-api link into the app is gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: retired))

        // Someone else's `visualizer-api` stays.
        XCTAssertTrue(FileManager.default.createFile(atPath: retired, contents: Data("mine".utf8)))
        XCTAssertFalse(link.removeRetiredLink())
        XCTAssertEqual(FileManager.default.contents(atPath: retired), Data("mine".utf8))
    }

    // MARK: PATH

    func testPathStatus() {
        let homePath = home.path
        XCTAssertEqual(CommandLineToolLink.isOnPath("/usr/bin:\(homePath)/.local/bin", home: home), true)
        XCTAssertEqual(CommandLineToolLink.isOnPath("\(homePath)/.local/bin/:/bin", home: home), true)
        XCTAssertEqual(CommandLineToolLink.isOnPath("~/.local/bin:/bin", home: home), true)
        XCTAssertEqual(CommandLineToolLink.isOnPath("$HOME/.local/bin", home: home), true)
        XCTAssertEqual(CommandLineToolLink.isOnPath("/usr/bin:/bin:\(homePath)/bin", home: home), false)
        XCTAssertEqual(CommandLineToolLink.isOnPath(".local/bin", home: home), false)
        XCTAssertNil(CommandLineToolLink.isOnPath(nil, home: home))
    }
}
