import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// #143: Hermes rows from the Linux collector carry context (used, limit,
/// fraction) the way the Mac reads it: the profile's `config.yaml` capacity,
/// the gateway's prompt reading or a single-call counter step, and nothing
/// invented when a value is unknown. Fixture homes only; nothing reads a real
/// Hermes home.
final class LinuxHermesContextTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-12T08:00:00Z")!
    private var fixture: HermesFixture { HermesFixture(now: now) }
    private var folder: URL!
    private var root: URL { folder.appendingPathComponent("hermes-home", isDirectory: true) }

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("profiles"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func processes() -> FixedProcessTable {
        FixedProcessTable([CollectorProcess(pid: ProcessInfo.processInfo.processIdentifier,
                                            executablePath: "/usr/bin/fixture-collector")])
    }

    private func collector() -> HermesCollector { HermesCollector(root: root, machineID: "linux-fixture") }

    private func json(_ row: CollectorSession) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
    }

    private func writeConfig(_ profile: String, _ text: String) throws {
        let folder = root.appendingPathComponent("profiles/\(profile)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appendingPathComponent("config.yaml"))
    }

    /// The shape stock Hermes writes for a profile pinned to a declared window.
    private let declaredConfig = """
    model:
      default: gpt-6.1-sol
      provider: openai-codex
      context_length: 400000
    agent:
      reasoning_effort: high
    personality: 'A long persona
      written over several lines'
    """

    private func openSession(_ id: String, model: String?, provider: String?, input: Int,
                             calls: Int? = nil) -> HermesFixture.Session {
        .init(id: id, startedAgo: 900, lastActivityAgo: 30, model: model, billingProvider: provider,
              input: input, messages: 2, calls: calls)
    }

    // MARK: - Capacity from config.yaml

    func testDeclaredContextLengthGivesLimitAndFraction() throws {
        try writeConfig("alpha", declaredConfig)
        try fixture.profile("alpha", root: root, sessions: [
            openSession("a-root", model: "gpt-6.1-sol", provider: "openai-codex", input: 500),
        ], routing: [(key: "agent:alpha:cli:fixture", session: "a-root", promptTokens: 100_000)])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        XCTAssertEqual(row.contextUsed, 100_000)
        XCTAssertEqual(row.contextLimit, 400_000, "the profile's declared length, not the catalogue's 1.05M")
        XCTAssertEqual(row.contextFraction, 0.25)
        let document = try json(row)
        XCTAssertEqual(document["contextFraction"] as? Double, 0.25)
        XCTAssertEqual(document["contextLimit"] as? Int, 400_000)
    }

    func testNoConfigAndUncataloguedModelLeavesLimitAndFractionUnknown() throws {
        try fixture.profile("bravo", root: root, sessions: [
            openSession("b-root", model: "fixture-model-alpha", provider: "fixture-backend-beta", input: 500),
        ], routing: [(key: "agent:bravo:cli:fixture", session: "b-root", promptTokens: 42_000)])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        XCTAssertEqual(row.contextUsed, 42_000, "the reading is known")
        let document = try json(row)
        XCTAssertNil(document["contextLimit"], "no declared or catalogued window: unknown, not a generic 200K")
        XCTAssertNil(document["contextFraction"], "no fraction without a known window")
    }

    func testNoConfigUsesTheCataloguedWindowOfAKnownModel() throws {
        try fixture.profile("charlie", root: root, sessions: [
            openSession("c-root", model: "claude-sonnet-5-5", provider: "fixture-backend-beta", input: 500),
        ], routing: [(key: "agent:charlie:cli:fixture", session: "c-root", promptTokens: 250_000)])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        let catalogued = try XCTUnwrap(ModelPricingRegistry.knownContextWindowLimit(forModel: "claude-sonnet-5-5"))
        XCTAssertEqual(row.contextLimit, catalogued, "the Mac's knownContextWindowLimit")
        XCTAssertEqual(row.contextFraction, (250_000 / Double(catalogued) * 1_000).rounded() / 1_000)
    }

    func testIncompleteConfigCountsAsNoConfig() throws {
        try writeConfig("delta", """
        model:
          default: gpt-6.1-sol
          provider: openai-codex
          context_length: lots
        """)
        try fixture.profile("delta", root: root, sessions: [
            openSession("d-root", model: "fixture-model-alpha", provider: "openai-codex", input: 500),
        ], routing: [(key: "agent:delta:cli:fixture", session: "d-root", promptTokens: 9_000)])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        XCTAssertEqual(row.contextUsed, 9_000)
        XCTAssertNil(row.contextLimit, "an unreadable consumed value fails the whole generation, as on the Mac")
        XCTAssertNil(row.contextFraction)
    }

    func testOnAFallbackTheAnsweringModelsWindowIsUsed() throws {
        try writeConfig("echo", """
        model:
          default: gpt-6.1-sol
          provider: openai-codex
          context_length: 400000
        fallback_providers:
          - provider: fixture-fallback
            model: fixture-model-fallback
        providers:
          fixture-fallback:
            models:
              fixture-model-fallback:
                context_length: 65536
        """)
        try fixture.profile("echo", root: root, sessions: [
            openSession("e-root", model: "gpt-6.1-sol", provider: "openai-codex", input: 500),
        ], usage: [.init(session: "e-root", model: "fixture-model-fallback", provider: "fixture-fallback")],
           routing: [(key: "agent:echo:cli:fixture", session: "e-root", promptTokens: 32_768)])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        XCTAssertEqual(row.model, "fixture-model-fallback")
        XCTAssertEqual(row.contextLimit, 65_536, "the primary's 400K does not describe the fallback model")
        XCTAssertEqual(row.contextFraction, 0.5)
    }

    func testNoReadingYetKeepsTheWindowButNoFraction() throws {
        try writeConfig("foxtrot", declaredConfig)
        try fixture.profile("foxtrot", root: root, sessions: [
            openSession("f-root", model: "gpt-6.1-sol", provider: "openai-codex", input: 90_000, calls: 7),
        ])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        let document = try json(row)
        XCTAssertNil(document["contextUsed"], "no gateway reading and no single-call step seen yet")
        XCTAssertNil(document["contextFraction"], "never measured against an assumed reading")
        XCTAssertEqual(row.contextLimit, 400_000, "the Mac's contextWindowLimitHint")
    }

    // MARK: - Prompt counter steps (no gateway)

    func testSingleCallStepBetweenPassesGivesTheCallsPrompt() throws {
        try writeConfig("golf", declaredConfig)
        let database = try fixture.profile("golf", root: root, sessions: [
            openSession("g-root", model: "gpt-6.1-sol", provider: "openai-codex", input: 150_000, calls: 5),
        ])
        let reader = collector()
        let first = try XCTUnwrap(try reader.collect(processes: processes(), now: now).sessions.first)
        XCTAssertNil(first.contextUsed, "a multi-call session first seen has no reading yet")
        XCTAssertNil(first.contextFraction)

        // One more call: the counters grow by exactly that call's prompt.
        let writer = try FixtureDatabases.Writer(database)
        try writer.execute(["UPDATE sessions SET api_call_count=6, input_tokens=160000, cache_read_tokens=30000 WHERE id='g-root';"])
        writer.close()
        try FixtureDatabases.touch(database, now.addingTimeInterval(-30))
        let second = try XCTUnwrap(try reader.collect(processes: processes(), now: now).sessions.first)
        XCTAssertEqual(second.contextUsed, 40_000)
        XCTAssertEqual(second.contextLimit, 400_000)
        XCTAssertEqual(second.contextFraction, 0.1)

        // An unchanged pass keeps it; a fresh collector (a restart) has no
        // sample to step from, so it is unknown again, never guessed.
        XCTAssertEqual(try reader.collect(processes: processes(), now: now).sessions.first?.contextUsed, 40_000)
        XCTAssertNil(try collector().collect(processes: processes(), now: now).sessions.first?.contextUsed)
    }

    func testGatewayReadingWinsOverCounterStep() throws {
        try fixture.profile("hotel", root: root, sessions: [
            openSession("h-root", model: "fixture-model-alpha", provider: "fixture-backend-beta", input: 12_000, calls: 1),
        ], routing: [(key: "agent:hotel:cli:fixture", session: "h-root", promptTokens: 7_000)])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        XCTAssertEqual(row.contextUsed, 7_000, "the gateway's last_prompt_tokens, not the one-call total")
    }

    func testDelegatedAgentCarriesItsOwnContext() throws {
        try writeConfig("india", declaredConfig + """

        providers:
          fixture-backend-epsilon:
            models:
              fixture-model-delta:
                context_length: 65536
        """)
        try fixture.profile("india", root: root, sessions: [
            openSession("i-root", model: "gpt-6.1-sol", provider: "openai-codex", input: 500),
            // One call, first seen: its total IS that call's prompt.
            .init(id: "i-agent", source: "subagent", startedAgo: 600, endedAgo: 300, lastActivityAgo: 300,
                  parent: "i-root", model: "fixture-model-delta", billingProvider: "fixture-backend-epsilon",
                  input: 3_000, messages: 2, calls: 1),
            // No window known for its model: no context at all.
            .init(id: "i-other", source: "subagent", startedAgo: 500, endedAgo: 200, lastActivityAgo: 200,
                  parent: "i-root", model: "fixture-model-zeta", billingProvider: "fixture-backend-epsilon",
                  input: 3_000, messages: 2, calls: 1),
        ])
        let row = try XCTUnwrap(try collector().collect(processes: processes(), now: now).sessions.first)
        let agent = try XCTUnwrap(row.children.first { $0.model == "fixture-model-delta" })
        XCTAssertEqual(agent.contextUsed, 3_000)
        XCTAssertEqual(agent.contextLimit, 65_536)
        XCTAssertEqual(agent.contextFraction, 0.046)
        let other = try json(try XCTUnwrap(row.children.first { $0.model == "fixture-model-zeta" }))
        for key in ["contextUsed", "contextLimit", "contextFraction"] {
            XCTAssertNil(other[key], "\(key): the Mac exports an agent's context only as a whole")
        }
    }

    // MARK: - Shared Core rules (the Mac scanner calls the same code)

    func testConfigParseReadsWhatTheMacReads() throws {
        let config = try XCTUnwrap(HermesProfileConfig.parse(declaredConfig + """

        compression:
          threshold: 0.7
        providers:
          fixture-backend:
            models:
              fixture-model:
                context_length: 131_072
        """))
        XCTAssertEqual(config.model, "gpt-6.1-sol")
        XCTAssertEqual(config.provider, "openai-codex")
        XCTAssertEqual(config.effort, "high")
        XCTAssertEqual(config.contextWindowLimit, 400_000)
        XCTAssertEqual(config.compressionRatio, 0.7)
        XCTAssertEqual(config.modelContextLengths, ["fixture-backend": ["fixture-model": 131_072]])
        XCTAssertEqual(config.primaryRoute, .init(provider: "openai-codex", model: "gpt-6.1-sol"))

        let bare = try XCTUnwrap(HermesProfileConfig.parse("model:\n  default: m\n  provider: p\n"))
        XCTAssertNil(bare.contextWindowLimit, "no declared length")
        XCTAssertEqual(bare.compressionRatio, 0.50, "no compression section runs on Hermes' own default")
        XCTAssertNil(HermesProfileConfig.parse("model:\n  default: m\n"), "no provider: not a complete generation")
        XCTAssertNil(HermesProfileConfig.parse("model:\n  default: m\n  provider: p\n  context_length: 12\n"),
                     "a length outside the valid range fails the generation")
        XCTAssertNil(HermesProfileConfig.parse("model:\n  default: m\n  provider: p\ncompression:\n  enabled: true\n"),
                     "a compression section without a threshold fails closed")
    }

    func testSessionWindowRule() {
        func limit(_ model: String?, _ provider: String?, fallback: Bool = false,
                   declared: [String: [String: Int]] = [:], profileModel: String? = nil, profileLimit: Int? = nil) -> Int? {
            HermesSessionRules.sessionContextWindowLimit(model: model, provider: provider, onFallback: fallback,
                                                         declared: declared, profileModel: profileModel,
                                                         profileContextLimit: profileLimit)
        }
        XCTAssertEqual(limit("gpt-6.1-sol", "openai-codex", profileModel: "gpt-6.1-sol", profileLimit: 400_000), 400_000)
        XCTAssertEqual(limit("gpt-5.5", "openai-codex"), 272_000, "the route-aware rule without a declaration")
        XCTAssertNil(limit("fixture-model", "fixture-backend"), "unknown stays unknown")
        XCTAssertEqual(limit("fixture-model", "fixture-backend", fallback: true,
                             declared: ["fixture-backend": ["fixture-model": 65_536]],
                             profileModel: "gpt-6.1-sol", profileLimit: 400_000), 65_536)
        XCTAssertNil(limit("fixture-model", "fixture-backend", fallback: true,
                           profileModel: "gpt-6.1-sol", profileLimit: 400_000),
                     "on a fallback the primary's length is not the answering model's")
    }

    /// #235: Hermes' own resolved windows (`context_length_cache.yaml`).
    func testHermesResolvedWindowFile() {
        let codex = "https://chatgpt.com/backend-api/codex"
        let cache = HermesContextLengthCache.parse("""
        # comment
        context_lengths:
          gpt-6.2-sol@\(codex): 500000
          gpt-5.6-sol@\(codex)/: 372000
          'quoted@http://127.0.0.1:8000/v1': 65536
          bad@\(codex): 12
          junk@\(codex): many
          nobase: 400000
        bedrock_confirmed_v1:
          gpt-6.2-sol@\(codex): 999999
        """)
        XCTAssertEqual(cache.length(model: "gpt-6.2-sol", baseURL: codex), 500_000)
        XCTAssertEqual(cache.length(model: "gpt-6.2-sol", baseURL: codex + "/"), 500_000, "trailing slash is canonicalised, as in Hermes")
        XCTAssertEqual(cache.length(model: "gpt-5.6-sol", baseURL: codex), 372_000, "a legacy slashed row is still found")
        XCTAssertEqual(cache.length(model: "quoted", baseURL: "http://127.0.0.1:8000/v1"), 65_536)
        XCTAssertNil(cache.length(model: "bad", baseURL: codex), "an invalid length is not a window")
        XCTAssertNil(cache.length(model: "junk", baseURL: codex))
        XCTAssertNil(cache.length(model: "gpt-6.2-sol", baseURL: nil), "a model alone names no route")
        XCTAssertNil(cache.length(model: "gpt-6.2-sol", baseURL: "https://api.openai.com/v1"), "another route's window is not this one")
        XCTAssertEqual(cache.lengths.count, 3, "only context_lengths rows, never another section")

        func limit(fallback: Bool = false, profileLimit: Int? = nil, declared: [String: [String: Int]] = [:]) -> Int? {
            HermesSessionRules.sessionContextWindowLimit(model: "gpt-6.2-sol", provider: "openai-codex", baseURL: codex,
                onFallback: fallback, declared: declared, profileModel: "gpt-6.2-sol",
                profileContextLimit: profileLimit, resolved: cache)
        }
        XCTAssertEqual(limit(), 500_000, "Hermes' resolved window, not a guess")
        XCTAssertEqual(limit(profileLimit: 400_000), 400_000, "the profile's own declaration wins, as in Hermes")
        XCTAssertEqual(limit(fallback: true), 500_000)
        XCTAssertEqual(limit(fallback: true, declared: ["openai-codex": ["gpt-6.2-sol": 300_000]]), 300_000)
        XCTAssertNil(HermesSessionRules.sessionContextWindowLimit(model: "gpt-6.2-sol", provider: "openai-codex", baseURL: codex,
            onFallback: false, declared: [:], profileModel: "gpt-6.2-sol", profileContextLimit: nil), "no file: unknown")
        XCTAssertEqual(HermesSessionRules.childContextWindowLimit(model: "gpt-6.2-sol", provider: "openai-codex", baseURL: codex,
            declared: [:], profileModel: "other", profileContextLimit: 1_000_000, resolved: cache), 500_000)

        let unknown = TokenUsage(inputTokens: 0, cacheCreationInputTokens: 0, cacheReadInputTokens: 0, outputTokens: 0,
            model: "gpt-6.2-sol", contextWindowUsedOverride: 218_039, requiresKnownContextWindow: true)
        XCTAssertNil(unknown.contextUsageFraction, "unknown window: no percentage")
        XCTAssertEqual(unknown.contextWindowLimit, 0)
        let known = TokenUsage(inputTokens: 0, cacheCreationInputTokens: 0, cacheReadInputTokens: 0, outputTokens: 0,
            model: "gpt-6.2-sol", contextWindowUsedOverride: 218_039, contextWindowLimitOverride: 500_000, requiresKnownContextWindow: true)
        XCTAssertEqual(known.contextUsageFraction ?? -1, 218_039.0 / 500_000.0, accuracy: 1e-9)
        let registered = TokenUsage(inputTokens: 0, cacheCreationInputTokens: 0, cacheReadInputTokens: 0, outputTokens: 0,
            model: "claude-opus-5-5[1m]", contextWindowUsedOverride: 100_000, requiresKnownContextWindow: true)
        XCTAssertEqual(registered.contextWindowLimit, 1_000_000, "a registered model keeps its listed window")
    }

    func testPromptCounterFillKeepsOnlyTheReadsSamples() {
        func record(_ id: String, calls: Int, input: Int, gateway: Int? = nil) -> HermesSessionRules.SessionRecord {
            var record = HermesSessionRules.SessionRecord(
                id: id, profileName: "kilo", title: nil, source: "cli",
                startedAt: now, endedAt: nil, lastActivityAt: nil, activityDescription: nil, parentSessionID: nil,
                model: "fixture-model", effort: nil, billingProvider: nil, billingBaseURL: nil, billingMode: nil,
                fallbackActive: nil, apiCallCount: calls, toolCallCount: nil, compactionCount: nil,
                inputTokens: input, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0, estimatedCostUSD: nil)
            record.contextWindowUsed = gateway
            return record
        }
        typealias Sample = HermesSessionRules.PromptCounterSample
        let first = Sample.filling([record("one", calls: 4, input: 1_000), record("two", calls: 1, input: 800),
                                    record("three", calls: 1, input: 900, gateway: 50)], previous: [:])
        XCTAssertEqual(first.records.map(\.contextWindowUsed), [nil, 800, 50])
        XCTAssertEqual(Set(first.samples.keys), ["one", "two", "three"])
        let second = Sample.filling([record("one", calls: 5, input: 1_300)], previous: first.samples)
        XCTAssertEqual(second.records.first?.contextWindowUsed, 300)
        XCTAssertEqual(Set(second.samples.keys), ["one"], "sessions no longer read drop their samples")
    }
}
