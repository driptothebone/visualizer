import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #200: the app's own `settings set sources.folder-…` adapter
/// (`AppControlHost.sourceFolderChange`, the branch `setSetting` takes for a
/// tool folder), over an isolated defaults suite and a temporary home folder.
/// `settings list` shows a folder as a label (`~/…` or a last component), so
/// the old comparison of that label with the typed path called every repeat
/// of a full path a change. The answer must carry the owner's own result.
final class SourceFolderSettingAdapterTests: XCTestCase {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vz200-folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    private func set(_ id: String, _ text: String, home: URL, defaults: UserDefaults,
                     file: StaticString = #filePath, line: UInt = #line) throws -> SettingChangeResult {
        let spec = try XCTUnwrap(SettingsCatalog.spec(id), file: file, line: line)
        let value = try SettingsCatalog.parse(text, for: spec).get()
        let reply = try XCTUnwrap(AppControlHost.sourceFolderChange(spec, value, home: home, defaults: defaults),
                                  "a tool folder takes the folder branch", file: file, line: line)
        guard case .ok(let json, _) = reply else {
            XCTFail("\(id) \(text) was refused: \(reply)", file: file, line: line)
            throw CancellationError()
        }
        return try XCTUnwrap(SettingChangeResult(json: json), file: file, line: line)
    }

    @MainActor
    func testARepeatedSetIsUnchangedWhicheverWayThePathIsTyped() throws {
        let root = try scratch()
        let home = root.appendingPathComponent("home", isDirectory: true)
        let inHome = home.appendingPathComponent("tools/claude", isDirectory: true)
        let outside = root.appendingPathComponent("elsewhere/codex", isDirectory: true)
        for folder in [inHome, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let defaults = isolatedDefaults("vz200-folder-adapter")

        // A full path inside the home folder: shown as `~/…`, compared as the path.
        var answer = try set("sources.folder-claude", inHome.path, home: home, defaults: defaults)
        XCTAssertTrue(answer.changed)
        XCTAssertEqual(answer.warnings, [SourceFolderSettings.restartWarning])
        XCTAssertEqual(answer.setting.value, .string("~/tools/claude"), "the answer shows the label, never the full path")
        answer = try set("sources.folder-claude", inHome.path, home: home, defaults: defaults)
        XCTAssertFalse(answer.changed, "the same full path again changes nothing")
        XCTAssertEqual(answer.warnings, [], "no restart warning when nothing changed")
        answer = try set("sources.folder-claude", "~/tools/claude", home: home, defaults: defaults)
        XCTAssertFalse(answer.changed, "the same folder typed as ~/… changes nothing either")

        // A folder outside the home folder: shown as its last component only.
        answer = try set("sources.folder-codex", outside.path, home: home, defaults: defaults)
        XCTAssertTrue(answer.changed)
        XCTAssertEqual(answer.setting.value, .string("codex"))
        answer = try set("sources.folder-codex", outside.path, home: home, defaults: defaults)
        XCTAssertFalse(answer.changed, "a repeat of a path outside home is unchanged")
        XCTAssertEqual(defaults.string(forKey: "sources.codex.root"), outside.standardizedFileURL.path,
                       "the picker's own key holds the canonical folder")

        // Empty is Reset, once.
        answer = try set("sources.folder-codex", "", home: home, defaults: defaults)
        XCTAssertTrue(answer.changed)
        XCTAssertEqual(answer.setting.value, .string(""))
        answer = try set("sources.folder-codex", "", home: home, defaults: defaults)
        XCTAssertFalse(answer.changed)
    }

    @MainActor
    func testAMissingFolderIsRefusedAndOtherSettingsTakeTheGenericPath() throws {
        let root = try scratch()
        let defaults = isolatedDefaults("vz200-folder-adapter-refused")
        let spec = try XCTUnwrap(SettingsCatalog.spec("sources.folder-hermes"))
        let missing = try SettingsCatalog.parse(root.appendingPathComponent("missing").path, for: spec).get()
        guard case .failure(let failure)? = AppControlHost.sourceFolderChange(spec, missing, home: root, defaults: defaults) else {
            return XCTFail("a folder that does not exist is refused")
        }
        XCTAssertEqual(failure.code, "folder_not_found")
        XCTAssertNil(defaults.object(forKey: SourceFolderSettings.defaultsKey(try XCTUnwrap(SourceFolderSettings.kind(forSettingID: spec.id)))),
                     "nothing was stored")

        let theme = try XCTUnwrap(SettingsCatalog.spec("display.theme"))
        XCTAssertNil(AppControlHost.sourceFolderChange(theme, .string("standard"), home: root, defaults: defaults),
                     "every other setting keeps the generic read-compare-write path")
    }
}
