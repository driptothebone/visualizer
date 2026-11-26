import Foundation
import XCTest
import ClaudeVisualizerCore

/// Codex background commands become Blob World robots (1.5.8). Line shapes
/// mirror real codex-cli 0.167 rollouts captured on 2026-11-08 (values neutral).
final class CodexBackgroundCommandTests: XCTestCase {
    private func line(_ object: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }

    private func call(_ id: String, _ input: String, at t: String) -> String {
        line(["timestamp": t, "type": "response_item",
              "payload": ["type": "custom_tool_call", "call_id": id, "name": "exec", "input": input]])
    }

    private func output(_ id: String, _ json: String, at t: String) -> String {
        line(["timestamp": t, "type": "response_item",
              "payload": ["type": "custom_tool_call_output", "call_id": id,
                          "output": [["type": "input_text", "text": "Script completed\nWall time 1.2 seconds\nOutput:\n"],
                                     ["type": "input_text", "text": json]]]])
    }

    private func completed(_ handle: String, status: String, at t: String) -> String {
        line(["timestamp": t, "type": "event_msg",
              "payload": ["type": "item_completed",
                          "item": ["type": "CommandExecution", "process_id": handle,
                                   "command": ["/bin/zsh", "-lc", "sleep 300 && echo x"], "status": status]]])
    }

    private func parse(_ lines: [String]) throws -> CodexParserState {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-robots-\(UUID().uuidString).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let state = CodexParserState()
        CodexParser.parseIncremental(from: url.path, into: state)
        return state
    }

    private let start = #"text(await tools.exec_command({cmd:"sleep 300 && echo probe-done",yield_time_ms:1000}));"#

    func testRunningCommandOpensRobotAndCompletionClosesIt() throws {
        let running = #"{"chunk_id":"c5f3f9","wall_time_seconds":1.0,"session_id":52694,"original_token_count":0,"output":""}"#
        var lines = [call("c1", start, at: "2026-01-01T10:00:00.000Z"),
                     output("c1", running, at: "2026-01-01T10:00:01.000Z")]
        let open = try parse(lines)
        XCTAssertEqual(open.openBackgroundCommands.map(\.handle), ["52694"])
        XCTAssertEqual(open.openBackgroundCommands.first?.label, "sleep")

        lines.append(completed("52694", status: "failed", at: "2026-01-01T10:01:05.000Z"))
        XCTAssertTrue(try parse(lines).openBackgroundCommands.isEmpty, "/stop (failed) closes the robot")
    }

    func testCommandThatFinishesInsideItsYieldNeverOpens() throws {
        let done = #"{"chunk_id":"504447","wall_time_seconds":0.4,"exit_code":0,"original_token_count":1,"output":"ok\n"}"#
        let state = try parse([call("c1", start, at: "2026-01-01T10:00:00.000Z"),
                               output("c1", done, at: "2026-01-01T10:00:01.000Z")])
        XCTAssertTrue(state.openBackgroundCommands.isEmpty)
    }

    func testPollingTheSameHandleDoesNotDuplicate() throws {
        let running = #"{"chunk_id":"a","wall_time_seconds":1.0,"session_id":45815,"output":""}"#
        let poll = #"text(await tools.write_stdin({session_id:45815,chars:"",yield_time_ms:60000}));"#
        let state = try parse([call("c1", start, at: "2026-01-01T10:00:00.000Z"),
                               output("c1", running, at: "2026-01-01T10:00:01.000Z"),
                               call("c2", poll, at: "2026-01-01T10:00:02.000Z"),
                               output("c2", running, at: "2026-01-01T10:00:03.000Z")])
        XCTAssertEqual(state.openBackgroundCommands.count, 1, "a poll is not a new command")
    }

    func testFunctionCallFormAndLegacyRunningText() throws {
        let fn = line(["timestamp": "2026-01-01T10:00:00.000Z", "type": "response_item",
                       "payload": ["type": "function_call", "call_id": "f1", "name": "exec_command",
                                   "arguments": #"{"cmd":"npm run dev --port 3000"}"#]])
        let out = line(["timestamp": "2026-01-01T10:00:01.000Z", "type": "response_item",
                        "payload": ["type": "function_call_output", "call_id": "f1",
                                    "output": "Process running with session ID 777\nOutput:\n"]])
        let state = try parse([fn, out])
        XCTAssertEqual(state.openBackgroundCommands.map(\.handle), ["777"])
        XCTAssertEqual(state.openBackgroundCommands.first?.label, "npm run")
    }

    func testRobotsNeedALiveCodexOwnerAndNeverCarryArguments() {
        let open = [CodexBackgroundCommandRules.OpenCommand(handle: "9", label: "sleep", startedAt: nil)]
        XCTAssertTrue(CodexBackgroundCommandRules.tasks(open: open, ownerAlive: false).isEmpty)
        let tasks = CodexBackgroundCommandRules.tasks(open: open, ownerAlive: true)
        XCTAssertEqual(tasks.map(\.id), ["codex-9"])
        XCTAssertEqual(tasks.first?.kind, "shell")
        XCTAssertNil(CodexBackgroundCommandRules.label(fromCallInput: "text(await tools.web_search({q:\"x\"}));"))
    }
}
