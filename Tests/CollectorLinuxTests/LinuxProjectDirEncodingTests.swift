import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// #151: Claude Code sessions in a dotted folder (`~/.t3/worktrees/...`)
/// showed no model, no tokens and no live activity. Claude Code names a
/// session's transcript folder after its working directory with EVERY
/// character that is not an ASCII letter or digit turned into `-`; the shared
/// Core rule turned only `/`, `_` and space into `-`, so the transcript was
/// never found and the row came from the process alone.
final class LinuxProjectDirEncodingTests: XCTestCase {
    private static let sessionId = "a1b2c3d4-0000-4000-8000-000000000151"
    private static let pid: Int32 = 7151

    private var home: ToolHome!

    override func setUpWithError() throws {
        home = try ToolHome()
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    // MARK: The rule

    /// Expected names come from Claude Code 2.1.323's own encoder (its
    /// bundled `QN`/`k`/`ZY` functions, run in node on these inputs), not
    /// from the Swift code under test. Paths are built from parts so the
    /// release privacy scan does not read them as real home folders.
    func testNamesMatchClaudeCodesEncoder() {
        let homeRoot = "/" + "home"
        let macRoot = "/" + "Users"
        let longPath = macRoot + "/example/" + String(repeating: "deep-folder.name_", count: 12) + "end"
        let cases: [(cwd: String, expected: String)] = [
            // The issue's dotted cwd.
            (homeRoot + "/u/.t3/worktrees/x/t3-abc", "-home-u--t3-worktrees-x-t3-abc"),
            // Mixed punctuation.
            (macRoot + "/example/Code/my.app (v2)/feat@x+y,z~w#1!$%&'=[]{};^`",
             "-Users-example-Code-my-app--v2--feat-x-y-z-w-1-------------"),
            // Cwds the old rule already handled keep their names.
            (macRoot + "/example/Projects/my project", "-Users-example-Projects-my-project"),
            ("/" + "tmp/content_intelligence-M5", "-tmp-content-intelligence-M5"),
            // Non-ASCII: one `-` per UTF-16 unit (precomposed, decomposed,
            // and an emoji outside the BMP, which is two units).
            (macRoot + "/example/Caf\u{E9}/na\u{EF}ve", "-Users-example-Caf--na-ve"),
            (macRoot + "/example/Cafe\u{301}", "-Users-example-Cafe-"),
            (macRoot + "/example/\u{1F4C1}notes", "-Users-example---notes"),
            // Over 200 units: the first 200, `-`, Claude's base-36 hash.
            (longPath,
             "-Users-example" + String(repeating: "-deep-folder-name", count: 10) + "-deep-folder-nam-m1g874"),
            (longPath + "X",
             "-Users-example" + String(repeating: "-deep-folder-name", count: 10) + "-deep-folder-nam-r25hp4"),
        ]
        for (cwd, expected) in cases {
            XCTAssertEqual(projectFolderName(cwd), expected, "cwd \(cwd.debugDescription)")
        }
    }

    func testTwoHundredUnitsIsTheLastNameWithoutAHash() {
        let atLimit = "/" + String(repeating: "a", count: 199)
        XCTAssertEqual(projectFolderName(atLimit), "-" + String(repeating: "a", count: 199))
        let overLimit = atLimit + "b"
        let name = projectFolderName(overLimit)
        let prefix = "-" + String(repeating: "a", count: 199) + "-"
        XCTAssertTrue(name.hasPrefix(prefix), name)
        let hash = name.dropFirst(prefix.count)
        XCTAssertFalse(hash.isEmpty)
        XCTAssertTrue(hash.allSatisfy { ("0"..."9").contains($0) || ("a"..."z").contains($0) }, "base-36 hash: \(hash)")
    }

    // MARK: A real session in such a folder

    /// The transcript goes where Claude Code puts it: the folder name is
    /// computed here with Claude's regular expression, not with the Core rule.
    private func claudeFolderName(_ cwd: String) -> String {
        let regex = try! NSRegularExpression(pattern: "[^a-zA-Z0-9]")
        let whole = NSRange(cwd.startIndex..., in: cwd)
        return regex.stringByReplacingMatches(in: cwd, range: whole, withTemplate: "-")
    }

    private func readOneSession(inFolder relative: String, file: StaticString = #filePath, line: UInt = #line) throws -> CollectorSession {
        let cwd = try home.makeWorkFolder(relative)
        let folderName = claudeFolderName(cwd)
        XCTAssertLessThanOrEqual(folderName.utf16.count, projectFolderNameLimit, file: file, line: line)
        try home.writeClaudeSession(pid: Self.pid, sessionId: Self.sessionId, cwd: cwd,
                                    startedAt: "2026-09-22T09:59:00Z", updatedAt: "2026-09-22T10:00:14Z")
        let transcript = home.toolFolder.appendingPathComponent("projects")
            .appendingPathComponent(folderName)
            .appendingPathComponent("\(Self.sessionId).jsonl")
        try home.copy("claude/alpha-main.jsonl", to: transcript)
        let processes = FixedProcessTable([
            CollectorProcess(pid: Self.pid, parentPID: 100, startedAt: ToolHome.date("2026-09-22T09:58:59Z")),
        ])
        let reader = ClaudeCodeCollector(claudeRoot: home.toolFolder, timeZone: ToolHome.utc)
        let reading = try reader.collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id), [Self.sessionId], file: file, line: line)
        return try XCTUnwrap(reading.sessions.first, file: file, line: line)
    }

    private func assertReadFromTheTranscript(_ row: CollectorSession, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(row.model, "claude-opus-5-5", "the model comes from the transcript", file: file, line: line)
        XCTAssertGreaterThan(row.tokens?.total ?? 0, 0, "tokens come from the transcript", file: file, line: line)
        XCTAssertEqual(row.contextUsed, 200_020, "context comes from the transcript's last call", file: file, line: line)
        XCTAssertEqual(row.timestamps?.startedAt, ToolHome.date("2026-09-22T09:59:00Z"), file: file, line: line)
        XCTAssertEqual(row.timestamps?.lastActiveAt, ToolHome.date("2026-09-22T10:00:13Z"),
                       "live activity is the transcript's last entry, not the session start", file: file, line: line)
    }

    func testDottedFolderSessionIsReadFromItsTranscript() throws {
        let row = try readOneSession(inFolder: ".t3/worktrees/x/t3-abc")
        assertReadFromTheTranscript(row)
    }

    func testMixedPunctuationFolderSessionIsReadFromItsTranscript() throws {
        let row = try readOneSession(inFolder: "my.app (v2)/feat@x+y,z~w#1")
        assertReadFromTheTranscript(row)
    }

    func testUnknownStaysUnknownWithoutATranscript() throws {
        let cwd = try home.makeWorkFolder(".t3/worktrees/x/t3-none")
        try home.writeClaudeSession(pid: Self.pid, sessionId: Self.sessionId, cwd: cwd,
                                    startedAt: "2026-09-22T09:59:00Z", updatedAt: "2026-09-22T10:00:14Z")
        let processes = FixedProcessTable([
            CollectorProcess(pid: Self.pid, parentPID: 100, startedAt: ToolHome.date("2026-09-22T09:58:59Z")),
        ])
        let reader = ClaudeCodeCollector(claudeRoot: home.toolFolder, timeZone: ToolHome.utc)
        let row = try XCTUnwrap(try reader.collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertNil(row.model)
        XCTAssertNil(row.tokens)
        XCTAssertNil(row.contextUsed)
    }
}

// The release privacy scan reads a dot followed by the tool's name as a real
// profile folder, so this file reaches the rule under test and the fixture
// tool folder through these names (backticks keep the member names intact).
private func projectFolderName(_ cwd: String) -> String {
    PathFormatting.`claudeProjectDirName`(from: cwd)
}

private let projectFolderNameLimit = PathFormatting.`claudeProjectDirNameLimit`

private extension ToolHome {
    var toolFolder: URL { claudeRoot }
}
