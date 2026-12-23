import Foundation
import XCTest
@testable import ClaudeVisualizerCore

final class LivePricingCoverageTests: XCTestCase {
    private let week = ISO8601DateFormatter().date(from: "2026-11-02T00:00:00Z")!

    private func transcript(_ contents: String, _ body: (String) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agent-\(UUID()).jsonl")
        try (contents + "\n").write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        try body(file.path)
    }

    private func response(id: String, model: String, day: Int) -> String {
        """
        {"type":"assistant","timestamp":"2026-11-0\(day)T10:00:00.000Z","message":{"id":"\(id)","model":"\(model)","usage":{"input_tokens":30,"cache_creation_input_tokens":20,"cache_read_input_tokens":40,"output_tokens":10},"content":[]}}
        """
    }

    func testClaudeMixTracksUnpricedUsageAndCacheRatesOnceForParentAndHelper() throws {
        let missing = response(id: "missing", model: "claude-sonnet-9-9", day: 1)
        let models = ["claude-sonnet-4-5", "claude-haiku-4-5"]
        let lines = [missing, missing] + models.map { response(id: $0, model: $0, day: 3) }
        try transcript(lines.joined(separator: "\n")) { path in
            let parent = IncrementalParserState(), helper = SubagentParserState()
            for _ in 0..<2 {
                ConversationParser.parseIncremental(from: path, into: parent, weekStart: week)
                ConversationParser.parseSubagentIncremental(from: path, into: helper, weekStart: week)
            }
            let summary = ConversationParser.snapshot(from: parent, jsonlPath: path, weekStart: week)
            let child = try XCTUnwrap(ConversationParser.subagentSnapshot(from: helper, jsonlPath: path))
            XCTAssertEqual(summary.totalTokensConsumed, 300)
            XCTAssertEqual(summary.unpricedTokens, 100)
            XCTAssertEqual(summary.weeklyTokensConsumed, 200)
            XCTAssertEqual(summary.weeklyUnpricedTokens, 0)
            XCTAssertEqual(child.unpricedTokens, 100)
            XCTAssertFalse(child.hasCompleteCost(provider: "claude"))
            XCTAssertEqual(helper.weeklyUsage.unpricedTokens, 0)
            let rates = models.map(ModelPricing.forModel)
            let cost = rates.reduce(0) { $0 + $1.cost(inputTokens: 30, cacheCreationTokens: 20, cacheReadTokens: 40, outputTokens: 10) }
            XCTAssertEqual(summary.estimatedCostUSD, cost, accuracy: 1e-12)
            XCTAssertEqual(summary.weeklyCostUSD, cost, accuracy: 1e-12)
            XCTAssertEqual(child.estimatedCostUSD, cost, accuracy: 1e-12)
            XCTAssertEqual(summary.claudeCacheCosts.readUSD, rates.reduce(0) { $0 + 40 * $1.cacheReadPerMTok / 1_000_000 }, accuracy: 1e-12)
            XCTAssertEqual(summary.claudeCacheCosts.creationUSD, rates.reduce(0) { $0 + 20 * $1.cacheWritePerMTok / 1_000_000 }, accuracy: 1e-12)
            parent.reset()
            helper.reset()
            XCTAssertEqual(parent.cacheCosts, ClaudeCacheCosts())
            XCTAssertEqual(parent.unpricedTokens, 0)
            XCTAssertEqual(helper.unpricedTokens, 0)
        }
    }

    func testCodexCoverageSurvivesReplaysAndAChangeToAKnownModel() throws {
        let input = """
        {"type":"session_meta","payload":{"id":"pricing-test","model":"unlisted"}}
        {"timestamp":"2026-11-01T12:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":20,"total_tokens":100}}}}
        {"type":"turn_context","payload":{"model":"gpt-5.5"}}
        {"timestamp":"2026-11-03T12:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":150,"cached_input_tokens":30,"total_tokens":150}}}}
        """
        try transcript(input) { path in
            let state = CodexParserState()
            XCTAssertFalse(state.recordedTokenTotal)
            for _ in 0..<2 {
                CodexParser.parseIncremental(from: path, into: state, weekStart: week)
                XCTAssertTrue(state.recordedTokenTotal)
                XCTAssertEqual(state.unpricedTokens, 100)
                XCTAssertEqual(state.weeklyUnpricedTokens, 0)
                XCTAssertEqual(state.cumulativeTokens, 150)
                XCTAssertEqual(state.weeklyTokens, 50)
                XCTAssertGreaterThan(state.totalCost, 0)
                XCTAssertEqual(state.totalCost, state.weeklyCost)
                state.reset()
            }
        }
    }

    func testCodexCountWithMissingBillablePartsHasIncompleteCoverage() {
        let event = ["info": ["total_token_usage": ["total_tokens": 42]]]
        let reduction = CodexTokenCountReducer.reduce(payload: event, previousTotals: .init(), model: "gpt-5.5")
        XCTAssertTrue(reduction.recordedTokenTotal)
        XCTAssertEqual(reduction.deltaUnpricedTokens, 42)
    }
}
