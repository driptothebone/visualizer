import Foundation
import SQLite3
import XCTest
import ClaudeVisualizerCore

/// The attribution read only parses messages added since the last round, but
/// must give exactly the answer a full read would, and start over on restore.
final class AttributionIncrementalReadTests: XCTestCase {
    func testIncrementalReadMatchesFullReadAndRestartsOnRestore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("attr-inc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git"); p.arguments = args
            p.standardOutput = Pipe(); p.standardError = Pipe(); try? p.run(); p.waitUntilExit()
        }
        let a = root.appendingPathComponent("repo-a"), b = root.appendingPathComponent("repo-b")
        for repo in [a, b] {
            git(["init", repo.path])
            git(["-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "f"])
        }
        let dbPath = root.appendingPathComponent("state.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ text: String) { XCTAssertEqual(sqlite3_exec(db, text, nil, nil, nil), SQLITE_OK, text) }
        func call(_ repo: URL) -> String {
            "'[{\"function\":{\"name\":\"terminal\",\"arguments\":\"{\\\"workdir\\\":\\\"\(repo.path)\\\"}\"}}]'"
        }
        sql("CREATE TABLE sessions(id TEXT, source TEXT, parent_session_id TEXT, started_at REAL); CREATE TABLE messages(id INTEGER PRIMARY KEY, session_id TEXT, tool_calls TEXT);")
        sql("INSERT INTO sessions VALUES ('s1','telegram',NULL,1793000000);")
        sql("INSERT INTO messages(session_id, tool_calls) VALUES ('s1', \(call(a)));")
        func repos() -> [String]? {
            UsageSessionAttributionReader.read(databasePath: dbPath, profileID: "p", installationID: "i")?
                .first { $0.sessionID == "s1" }?.repositories
        }
        XCTAssertEqual(repos(), ["repo-a"])
        sql("INSERT INTO messages(session_id, tool_calls) VALUES ('s1', \(call(b)));")
        XCTAssertEqual(repos(), ["repo-a", "repo-b"], "the appended message is folded into the cached rows")
        XCTAssertEqual(repos(), ["repo-a", "repo-b"], "an unchanged database gives the same answer")
        sql("DELETE FROM messages; INSERT INTO messages(id, session_id, tool_calls) VALUES (1, 's1', \(call(b)));")
        XCTAssertEqual(repos(), ["repo-b"], "a lower max id (restore) starts over instead of keeping old rows")
    }
}
