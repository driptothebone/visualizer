import XCTest
import ClaudeVisualizerCore

/// #235: Hermes' own resolved windows (`context_length_cache.yaml`), in the
/// shapes PyYAML's `safe_dump` writes them.
final class HermesContextLengthCacheTests: XCTestCase {
    let codex = "https://chatgpt.com/backend-api/codex"

    func testRowsLookupAndBedrockConfirmation() {
        let arn = "arn:aws:bedrock:eu-west-1:123456789012:application-inference-profile/" + String(repeating: "a", count: 40)
        let runtime = "https://bedrock-runtime.eu-west-1.amazonaws.com"
        let cache = HermesContextLengthCache.parse("""
        # comment
        context_lengths:
          gpt-6.2-sol@\(codex): 500000
          gpt-5.6-sol@\(codex)/: 372000
          'quoted@http://127.0.0.1:8000/v1': 65536
          ? \(arn)@\(runtime)
          : 300000
          legacy-guess@\(runtime): 200000
          openai.gpt-oss-120b@https://bedrock-mantle.us-east-1.api.aws/v1: 131072
          mantle-ok@https://bedrock-mantle.us-east-1.api.aws/v1: 128000
          nova@bedrock://: 300000
          fake@https://bedrock-runtime.example.com: 64000
          bad@\(codex): 12
          junk@\(codex): many
          nobase: 400000
        bedrock_confirmed_v1:
          ? \(arn)@\(runtime)
          : 300000
          legacy-guess@\(runtime): 128000
          mantle-ok@https://bedrock-mantle.us-east-1.api.aws/v1: 128000
          nova@bedrock://: 300000
        other_section:
          stray@\(codex): 999999
        """)
        XCTAssertEqual(cache.length(model: "gpt-6.2-sol", baseURL: codex), 500_000)
        XCTAssertEqual(cache.length(model: "gpt-6.2-sol", baseURL: codex + "/"), 500_000, "trailing slash canonicalised, as in Hermes")
        XCTAssertEqual(cache.length(model: "gpt-5.6-sol", baseURL: codex), 372_000, "a legacy slashed row is still found")
        XCTAssertEqual(cache.length(model: "quoted", baseURL: "http://127.0.0.1:8000/v1"), 65_536)
        XCTAssertEqual(cache.length(model: arn, baseURL: runtime), 300_000, "a long key in PyYAML's '? key / : value' form")
        XCTAssertNil(cache.length(model: "legacy-guess", baseURL: runtime), "an unconfirmed Bedrock row is ignored, as in Hermes")
        let mantle = "https://bedrock-mantle.us-east-1.api.aws/v1"
        XCTAssertNil(cache.length(model: "openai.gpt-oss-120b", baseURL: mantle, provider: "bedrock"), "Mantle on the bedrock provider needs confirmation too")
        XCTAssertEqual(cache.length(model: "mantle-ok", baseURL: mantle, provider: "bedrock"), 128_000)
        XCTAssertEqual(cache.length(model: "nova", baseURL: nil, provider: "bedrock"), 300_000, "Hermes keys an endpoint-less Bedrock route bedrock://")
        XCTAssertNil(cache.length(model: "nova", baseURL: nil), "without the provider, no route")
        XCTAssertEqual(cache.length(model: "fake", baseURL: "https://bedrock-runtime.example.com"), 64_000, "only AWS hosts are Bedrock")
        XCTAssertNil(cache.length(model: "bad", baseURL: codex), "an invalid length is not a window")
        XCTAssertNil(cache.length(model: "junk", baseURL: codex))
        XCTAssertNil(cache.length(model: "stray", baseURL: codex), "rows of another section are not windows")
        XCTAssertNil(cache.length(model: "gpt-6.2-sol", baseURL: nil), "a model alone names no route")
        XCTAssertNil(cache.length(model: "gpt-6.2-sol", baseURL: "https://api.openai.com/v1"), "another route's window is not this one")
    }

    func testReadIsEmptyForMissingOrOversizedFiles() throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("ctx-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(HermesContextLengthCache.read(profileDirectory: dir), .empty)
        let file = dir.appendingPathComponent(HermesContextLengthCache.fileName)
        try "context_lengths:\n  m@\(codex): 400000\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(HermesContextLengthCache.read(profileDirectory: dir).length(model: "m", baseURL: codex), 400_000)
        try Data(count: HermesContextLengthCache.maximumBytes + 1).write(to: file)
        XCTAssertEqual(HermesContextLengthCache.read(profileDirectory: dir), .empty)
    }

    func testSessionRuleOrderAndKnownOnlyUsage() {
        let cache = HermesContextLengthCache(lengths: ["gpt-6.2-sol@\(codex)": 500_000])
        func limit(fallback: Bool = false, profileLimit: Int? = nil, declared: [String: [String: Int]] = [:]) -> Int? {
            HermesSessionRules.sessionContextWindowLimit(model: "gpt-6.2-sol", provider: "openai-codex", baseURL: codex,
                onFallback: fallback, declared: declared, profileModel: "gpt-6.2-sol",
                profileContextLimit: profileLimit, resolved: cache)
        }
        XCTAssertEqual(limit(), 500_000, "Hermes' resolved window, not a guess")
        XCTAssertEqual(limit(profileLimit: 400_000), 400_000, "the profile's own declaration wins, as in Hermes")
        XCTAssertEqual(limit(fallback: true, declared: ["openai-codex": ["gpt-6.2-sol": 300_000]]), 300_000)
        XCTAssertNil(HermesSessionRules.sessionContextWindowLimit(model: "gpt-6.2-sol", provider: "openai-codex", baseURL: codex,
            onFallback: false, declared: [:], profileModel: "gpt-6.2-sol", profileContextLimit: nil), "no file: unknown")

        let unknown = TokenUsage(inputTokens: 0, cacheCreationInputTokens: 0, cacheReadInputTokens: 0, outputTokens: 0,
            model: "gpt-6.2-sol", contextWindowUsedOverride: 218_039, requiresKnownContextWindow: true)
        XCTAssertNil(unknown.contextUsageFraction, "unknown window: no percentage")
        XCTAssertEqual(unknown.contextWindowLimit, 0)
        XCTAssertEqual(unknown.contextWindowUsed, 218_039, "the measured tokens stay")
        XCTAssertEqual(OperationalRules.healthPhase(provider: .hermes, contextUsed: 218_039, usageFraction: nil), .unavailable)
        let registered = TokenUsage(inputTokens: 0, cacheCreationInputTokens: 0, cacheReadInputTokens: 0, outputTokens: 0,
            model: "claude-opus-5-5[1m]", contextWindowUsedOverride: 100_000, requiresKnownContextWindow: true)
        XCTAssertEqual(registered.contextWindowLimit, 1_000_000, "a registered model keeps its listed window")
    }
}
