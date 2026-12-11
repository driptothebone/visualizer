import ClaudeVisualizerCore
import XCTest

/// #22: a Codex session detail's cache breakdown priced lifetime tokens at
/// today's rate, while the session total prices every `token_count` event at
/// its own day's rate. GPT-5.6 Sol cost $4 / $0.40 / $20 per million input /
/// cached input / output until 30 November 2026 and $5 / $0.50 / $30 from
/// 1 December 2026. The breakdown must use the total's dated amounts.
final class CodexSessionCostSplit22Tests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-cost-split-22-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Cumulative totals of one `token_count` event on an accounting day.
    private struct Event {
        let day: String
        let input: Int
        let cached: Int
        let output: Int
    }

    private let lastPromotionalDay = "2026-11-30"
    private let firstListDay = "2026-12-01"

    private func timestamp(_ day: String) throws -> String {
        let midday = try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)).addingTimeInterval(12 * 3600)
        return ISO8601DateFormatter().string(from: midday)
    }

    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// Parses a rollout of `events` with the real incremental Codex parser.
    private func session(model: String, _ events: [Event]) throws -> ConversationStats {
        let first = try timestamp(try XCTUnwrap(events.first).day)
        var lines = [try line([
            "timestamp": first, "type": "session_meta",
            "payload": ["id": "rollout-22", "timestamp": first, "model": model],
        ])]
        for event in events {
            lines.append(try line([
                "timestamp": try timestamp(event.day), "type": "event_msg",
                "payload": ["type": "token_count", "info": ["total_token_usage": [
                    "input_tokens": event.input, "cached_input_tokens": event.cached,
                    "output_tokens": event.output, "total_tokens": event.input + event.output,
                ], "last_token_usage": [
                    "input_tokens": event.input, "cached_input_tokens": event.cached,
                    "output_tokens": event.output, "total_tokens": event.input + event.output,
                ]]],
            ]))
        }
        let path = folder.appendingPathComponent("rollout-22.jsonl").path
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
        let state = CodexParserState()
        CodexParser.parseIncremental(from: path, into: state)
        return CodexParser.snapshot(from: state, jsonlPath: path)
    }

    /// The lines the detail row shows, plus the old today's-rate lines.
    private func lines(_ stats: ConversationStats, model: String) -> (input: Double?, cached: Double?, todayInput: Double?, todayCached: Double?) {
        let shown = CodexCostParts.detailLines(model: model, parts: stats.codexCostParts)
        let today = ModelPricingRegistry.knownCodexPricing(forModel: model)
        let uncached = max(stats.totalInputTokens - stats.totalCacheRead, 0)
        return (shown.input, shown.cachedInput,
                today.map { Double(uncached) / 1_000_000 * $0.inputPerMTok },
                today.map { Double(stats.totalCacheRead) / 1_000_000 * $0.cachedInputPerMTok })
    }

    private func assertLinesAddUpToTheTotal(_ stats: ConversationStats, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(stats.codexCostParts.totalUSD, stats.estimatedCostUSD, accuracy: 1e-12,
                       "input + cached input + output = the session total", file: file, line: line)
    }

    /// A session wholly before the change keeps the promotional rates.
    func testSessionBeforeTheRateChangeUsesThePromotionalRates() throws {
        let model = "gpt-5.6-sol"
        let stats = try session(model: model, [Event(day: lastPromotionalDay, input: 100_000, cached: 60_000, output: 5_000)])
        let shown = lines(stats, model: model)
        // 40K x $4 = $0.16; 60K x $0.40 = $0.024; total adds 5K x $20 = $0.10.
        XCTAssertEqual(try XCTUnwrap(shown.input), 0.16, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(shown.cached), 0.024, accuracy: 1e-12)
        XCTAssertEqual(stats.estimatedCostUSD, 0.284, accuracy: 1e-12)
        assertLinesAddUpToTheTotal(stats)
        // The old breakdown (today's list rate) showed $0.20 and $0.03.
        XCTAssertEqual(try XCTUnwrap(shown.todayInput), 0.20, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(shown.todayCached), 0.03, accuracy: 1e-12)
    }

    /// A session wholly after the change uses the list rates.
    func testSessionAfterTheRateChangeUsesTheListRates() throws {
        let model = "gpt-5.6-sol"
        let stats = try session(model: model, [Event(day: firstListDay, input: 250_000, cached: 200_000, output: 10_000)])
        let shown = lines(stats, model: model)
        // 50K x $5 = $0.25; 200K x $0.50 = $0.10; total adds 10K x $30 = $0.30.
        XCTAssertEqual(try XCTUnwrap(shown.input), 0.25, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(shown.cached), 0.10, accuracy: 1e-12)
        XCTAssertEqual(stats.estimatedCostUSD, 0.65, accuracy: 1e-12)
        assertLinesAddUpToTheTotal(stats)
        XCTAssertEqual(try XCTUnwrap(shown.todayInput), try XCTUnwrap(shown.input), accuracy: 1e-12,
                       "today's rate is the dated rate here")
    }

    /// A session across the change prices each event on its own day.
    func testSessionAcrossTheRateChangePricesEachEventOnItsDay() throws {
        let model = "gpt-5.6-sol"
        let stats = try session(model: model, [
            Event(day: lastPromotionalDay, input: 100_000, cached: 60_000, output: 5_000),
            // Deltas: 250K input of which 200K cached, 10K output.
            Event(day: firstListDay, input: 350_000, cached: 260_000, output: 15_000),
        ])
        let shown = lines(stats, model: model)
        // Input: $0.16 (Nov) + $0.25 (Dec); cached: $0.024 + $0.10.
        XCTAssertEqual(try XCTUnwrap(shown.input), 0.41, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(shown.cached), 0.124, accuracy: 1e-12)
        XCTAssertEqual(stats.estimatedCostUSD, 0.934, accuracy: 1e-12)
        assertLinesAddUpToTheTotal(stats)
        // Old: 90K x $5 = $0.45 and 260K x $0.50 = $0.13, beside a $0.934 total.
        XCTAssertEqual(try XCTUnwrap(shown.todayInput), 0.45, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(shown.todayCached), 0.13, accuracy: 1e-12)
    }

    /// A model with no verified rate stays unpriced, like its total.
    func testUnknownModelStaysUnpriced() throws {
        let model = "gpt-unlisted-22"
        let stats = try session(model: model, [Event(day: firstListDay, input: 250_000, cached: 200_000, output: 10_000)])
        let shown = lines(stats, model: model)
        XCTAssertNil(shown.input)
        XCTAssertNil(shown.cached)
        XCTAssertEqual(stats.estimatedCostUSD, 0)
        XCTAssertEqual(stats.codexCostParts, CodexCostParts())
    }

    /// The long-context multipliers apply per request to the lines too, and
    /// the parts add up to the event's cost exactly.
    func testLongContextRequestSplitsWithItsMultipliers() throws {
        let price = try XCTUnwrap(ModelPricingRegistry.knownCodexPricing(forModel: "gpt-5.6-sol", onDay: firstListDay))
        let parts = price.costParts(inputTokens: 300_000, cachedInputTokens: 100_000, outputTokens: 10_000)
        XCTAssertEqual(parts.uncachedInputUSD, 2.0, accuracy: 1e-12, "200K x $5 x 2")
        XCTAssertEqual(parts.cachedInputUSD, 0.1, accuracy: 1e-12, "100K x $0.50 x 2")
        XCTAssertEqual(parts.outputUSD, 0.45, accuracy: 1e-12, "10K x $30 x 1.5")
        XCTAssertEqual(parts.totalUSD, price.cost(inputTokens: 300_000, cachedInputTokens: 100_000, outputTokens: 10_000))
    }
}
