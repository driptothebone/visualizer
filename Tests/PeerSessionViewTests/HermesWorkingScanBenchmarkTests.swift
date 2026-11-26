import Foundation
import SQLite3
import XCTest
import Darwin
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// Copy this file with cp to the detached baseline; no production edits there.
final class HermesWorkingScanBenchmarkTests: XCTestCase {
    func testWorkingScanBenchmark() async throws {
        let now = Date()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scan150r3-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("profiles/fixture")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try "model:\n  default: fixture-model\n  provider: openai\n".write(to: profile.appendingPathComponent("config.yaml"), atomically: true, encoding: .utf8)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repo.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift"))
        let start = try XCTUnwrap(source.range(of: "private static let sessionMetadataSelection ="))
        let end = try XCTUnwrap(source.range(of: "private static let sessionMetadataQuery", range: start.upperBound..<source.endIndex))
        let metadata = String(source[start.upperBound..<end.lowerBound])
        let expression = try NSRegularExpression(pattern: #"\bs\.([a-z_]+)"#)
        let columns = Set(expression.matches(in: metadata, range: NSRange(metadata.startIndex..., in: metadata)).map {
            String(metadata[Range($0.range(at: 1), in: metadata)!])
        }).union(["archived", "end_reason"])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(profile.appendingPathComponent("state.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func execute(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "benchmark-fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
            }
        }
        try execute("PRAGMA journal_mode=WAL; CREATE TABLE sessions (" + columns.sorted().map { "\"\($0)\"" }.joined(separator: ",") + "); CREATE TABLE gateway_routing(entry_json TEXT); CREATE TABLE messages(id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, timestamp REAL, tool_name TEXT, tool_calls TEXT, compacted INTEGER DEFAULT 0, active INTEGER DEFAULT 1, display_kind TEXT); CREATE INDEX msg_session ON messages(session_id); CREATE INDEX activity ON sessions(last_activity_at); CREATE INDEX ended ON sessions(ended_at);")
        for index in 1...100 {
            let at = now.timeIntervalSince1970
            try execute("INSERT INTO sessions(id,profile_name,source,title,started_at,last_activity_at,ended_at,last_activity_description,model,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens,api_call_count,archived) VALUES ('root-\(index)','fixture','telegram','Same title',\(at-3600),\(at-1),\(index == 1 ? "NULL" : String(at-3500)),'executing tool: Read','model-\(index)',100,10,0,0,1,0);")
            for message in 1...20 {
                try execute("INSERT INTO messages(session_id,role,content,timestamp) VALUES('root-\(index)','user','fixture',\(at-3600+Double(message)));")
            }
        }
        let scanner = HermesProviderScanService(profileDiscoveryURL: root.appendingPathComponent("profiles"), gatewayProfileReader: { $0.intersection(["fixture"]) }, promptSampleStorageURL: root.appendingPathComponent("samples.json"))
        _ = await scanner.scan(now: now)
        let workBefore = await scanner.workCounts
        var before = rusage(), after = rusage()
        getrusage(RUSAGE_CHILDREN, &before)
        let cpu = clock(), wall = ProcessInfo.processInfo.systemUptime
        for round in 1...30 {
            let time = now.timeIntervalSince1970 + Double(round) / 10
            try execute("UPDATE sessions SET input_tokens=input_tokens+10,api_call_count=api_call_count+1,last_activity_at=\(time) WHERE id='root-1'; INSERT INTO messages(session_id,role,content,timestamp) VALUES('root-1','user','next turn',\(time));")
            let snapshots = await scanner.scan(now: Date(timeIntervalSince1970: time))
            XCTAssertEqual(snapshots.first?.records.first(where: { $0.id == "root-1" })?.inputTokens, 100+round*10)
        }
        getrusage(RUSAGE_CHILDREN, &after)
        let workAfter = await scanner.workCounts
        print("SCAN150R3_RECORD_READS \(workAfter.recordReads-workBefore.recordReads)")
        func ms(_ t: timeval) -> Double { Double(t.tv_sec)*1000 + Double(t.tv_usec)/1000 }
        print("SCAN150R3_WORKING rounds=30 sessions=100 messages=2000 wallMs=\((ProcessInfo.processInfo.systemUptime-wall)*1000) parentCpuMs=\(Double(clock()-cpu)*1000/Double(CLOCKS_PER_SEC)) childCpuMs=\(ms(after.ru_utime)+ms(after.ru_stime)-ms(before.ru_utime)-ms(before.ru_stime))")
    }
}
