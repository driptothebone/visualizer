import Foundation
import SQLite3
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// Standalone so the identical fixture/harness can be copied to an untouched
/// detached origin/main worktree. Uses only the pre-#150-round-2 scanner API.
final class SessionScanBenchmarkTests: XCTestCase {
    func testSettledScanBenchmark() async throws {
        let now = Date()
        let recordCount = Int(ProcessInfo.processInfo.environment["SCAN150_BENCH_RECORDS"] ?? "100") ?? 100
        guard (3...100).contains(recordCount) else { XCTFail("benchmark record count must be 3...100"); return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scan150-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("profiles/fixture")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try "model:\n  default: fixture-model\n  provider: openai\n  context_length: 8192\n".write(
            to: profile.appendingPathComponent("config.yaml"), atomically: true, encoding: .utf8)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repo.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private static let sessionMetadataSelection ="))
        let end = try XCTUnwrap(source.range(of: "private static let sessionMetadataQuery", range: start.upperBound..<source.endIndex))
        let metadata = String(source[start.upperBound..<end.lowerBound])
        let expression = try NSRegularExpression(pattern: #"\bs\.([a-z_]+)"#)
        let columns = Set(expression.matches(in: metadata, range: NSRange(metadata.startIndex..., in: metadata)).map {
            String(metadata[Range($0.range(at: 1), in: metadata)!])
        }).union(["archived", "end_reason"])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(profile.appendingPathComponent("state.db").path, &db), SQLITE_OK)
        func execute(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "benchmark-fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
            }
        }
        do {
            try execute("CREATE TABLE sessions (" + columns.sorted().map { "\"\($0)\"" }.joined(separator: ",") + "); CREATE TABLE gateway_routing(entry_json TEXT); CREATE TABLE messages(id INTEGER, session_id TEXT, role TEXT, content TEXT, timestamp REAL, tool_name TEXT, tool_calls TEXT, compacted INTEGER DEFAULT 0, active INTEGER DEFAULT 1, display_kind TEXT);")
            // Three live conversations plus 97 durable historical records:
            // unchanged planning should not scale with the stored history.
            for index in 1...recordCount {
                let at = now.timeIntervalSince1970
                let started = at - (index <= 3 ? 20 : 3600)
                let active = at - (index <= 3 ? 1 : 3500)
                let ended = index <= 3 ? "NULL" : String(at - 3400)
                try execute("INSERT INTO sessions(id,profile_name,source,title,started_at,last_activity_at,ended_at,last_activity_description,model,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens,api_call_count,archived) VALUES ('root-\(index)','fixture','telegram','Same title',\(started),\(active),\(ended),'executing tool: Read','model-\(index)',\(index*100),10,0,0,1,0); INSERT INTO gateway_routing VALUES ('{\"session_id\":\"root-\(index)\",\"last_prompt_tokens\":\(index*1000)}');")
            }
        } catch {
            sqlite3_close(db)
            throw error
        }
        sqlite3_close(db)
        let scanner = HermesProviderScanService(profileDiscoveryURL: root.appendingPathComponent("profiles"),
            gatewayProfileReader: { $0.intersection(["fixture"]) },
            promptSampleStorageURL: root.appendingPathComponent("prompt-samples.json"))
        let first = await scanner.scan(now: now)
        XCTAssertEqual(first.count, 3)
        let cpu = clock()
        let wall = ProcessInfo.processInfo.systemUptime
        for round in 1...100 {
            let snapshots = await scanner.scan(now: now.addingTimeInterval(Double(round) / 10))
            XCTAssertEqual(snapshots.map(\.row), first.map(\.row), "unchanged output is identical")
        }
        print("SCAN150_BENCH rounds=100 records=\(recordCount) wallMs=\((ProcessInfo.processInfo.systemUptime-wall)*1000) cpuMs=\(Double(clock()-cpu)*1000/Double(CLOCKS_PER_SEC))")
    }
}
