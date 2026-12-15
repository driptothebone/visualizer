import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// Sanitized producer shapes: Codex tokens, Hermes providers and OpenCode OAuth.
/// All identities are synthetic; no fixture reads the account home or Keychain.
final class ComputerQuotaTests: XCTestCase {
    actor Transport: HermesCodexQuotaTransport {
        private(set) var calls = 0
        private var unavailable = false
        private let onRequest: (@Sendable () throws -> Void)?
        init(onRequest: (@Sendable () throws -> Void)? = nil) { self.onRequest = onRequest }
        func setUnavailable(_ value: Bool) { unavailable = value }
        func fetch(_ request: URLRequest, timeout: TimeInterval) async throws -> Data {
            calls += 1
            if unavailable { throw HermesCodexQuotaFailure.providerUnavailable }
            try onRequest?()
            XCTAssertEqual(request.url, HermesCodexQuotaReader.usageURL)
            XCTAssertEqual(request.httpMethod, "GET")
            let now = Date().timeIntervalSince1970
            return try JSONSerialization.data(withJSONObject: ["rate_limit": [
                "primary_window": ["used_percent": 23, "limit_window_seconds": 18000, "reset_at": now + 3600],
                "secondary_window": ["used_percent": 41, "limit_window_seconds": 604800, "reset_at": now + 86400]]])
        }
    }

    func directory() throws -> URL {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? ".build/test-scratch", isDirectory: true).appendingPathComponent("computer-quota-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func token(_ identity: String = "synthetic-account-a") throws -> String {
        let claims: [String: Any] = ["sub": "synthetic-subject", "https://api.openai.com/auth": ["chatgpt_account_id": identity]]
        let body = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "synthetic.\(body).signature"
    }

    func write(_ object: [String: Any], to home: URL) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: home.appendingPathComponent("auth.json"))
    }

    @MainActor
    func testDisplayPreferencesCannotChangeCollectionOrRefreshSchedule() async throws {
        let home = try directory(), jwt = try token()
        try write(["tokens": ["access_token": jwt, "id_token": jwt]], to: home.appendingPathComponent(".codex"))
        try write(hermes(jwt), to: home.appendingPathComponent(".hermes/profiles/MixedCase"))
        try write(["openai": ["type": "oauth", "access": jwt]], to: home.appendingPathComponent(".local/share/opencode"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let history = home.appendingPathComponent("history-sentinel.json")
        let bytes = Data(#"{"tokens":123,"cost":0.5}"#.utf8)
        try bytes.write(to: history)
        let sources = registry(home), transport = Transport(), now = Date()
        let coordinator = QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in
            Data(#"{"ok":true,"five_hour":{"utilization":12,"resets_at":"2099-01-01T00:00:00Z"}}"#.utf8)
        })
        let display = isolatedDefaults("computer-quota")
        let baseline = await coordinator.refresh(now: now)
        for key in ["hideProvider", "collapseSections", "hideIdle", "hideSleepers", "dashboardClosed", "noWindowEverOpened"] {
            display.set(true, forKey: key)
            let current = await coordinator.refresh(now: now.addingTimeInterval(1))
            XCTAssertEqual(current.codex.map(\.accountFingerprint), baseline.codex.map(\.accountFingerprint), key)
            XCTAssertEqual(current.codex.first?.observation?.rateLimits.sevenDay?.usedPercentage, 41, key)
            XCTAssertEqual(current.codex.first?.sourceLabels.count, 3, key)
            XCTAssertEqual(try Data(contentsOf: history), bytes, key)
        }
        let calls = await transport.calls
        XCTAssertEqual(calls, 1, "presentation must not restart the collection throttle")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/sessions").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/sessions").path))
    }

    func testStandaloneCodexSignInWithNoHermesOrSessions() async throws {
        let home = try directory()
        let jwt = try token()
        try write(["tokens": ["access_token": jwt, "id_token": jwt, "account_id": "synthetic-account-a"]], to: home)
        let transport = Transport()
        let registry = SourceRegistry(environment: ["CODEX_HOME": home.path], homeURL: home)
        let coordinator = await QuotaCoordinator(registry: { registry }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertNotNil(result.codex.first?.observation)
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
    }

    func testOwnerOneClaudeOneCodexInStandaloneAndBetaHome() async throws {
        let home = try directory()
        let jwt = try token()
        let login: [String: Any] = ["tokens": ["access_token": jwt, "id_token": jwt]]
        try write(login, to: home.appendingPathComponent(".codex"))
        try write(login, to: home.appendingPathComponent(".hermes/profiles/beta/home/.codex"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": "synthetic-claude-account"]]).write(to: home.appendingPathComponent(".claude.json"))
        let sources = registry(home)
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: Transport(), claudeProbe: { _ in
            Data(#"{"ok":true,"seven_day":{"utilization":10,"resets_at":"2099-01-05T00:00:00Z"}}"#.utf8)
        })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertEqual(result.claude.count, 1)
        XCTAssertNotNil(result.codex.first?.observation)
        XCTAssertNotNil(result.claude.first?.accountFingerprint)
    }

    func testAccountIsReprovedAfterTransportBeforePublishing() async throws {
        let home = try directory()
        let root = home.appendingPathComponent(".codex")
        let first = try token(), replacement = try token("synthetic-account-b")
        try write(["tokens": ["access_token": first, "id_token": first]], to: root)
        let bytes = try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": replacement, "id_token": replacement]])
        let url = root.appendingPathComponent("auth.json")
        let sources = registry(home)
        let transport = Transport(onRequest: { try bytes.write(to: url, options: .atomic) })
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertNil(result.codex.first?.observation)
        XCTAssertEqual(result.codex.first?.failure, .signInRequired)
    }

    func testFailureRetainsActualLastSuccessTimestampNotAttemptTime() async throws {
        let home = try directory()
        try write(hermes(try token()), to: home.appendingPathComponent(".hermes"))
        let sources = registry(home), now = Date()
        let transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let good = await coordinator.refresh(now: now)
        await transport.setUnavailable(true)
        let failed = await coordinator.refresh(now: now.addingTimeInterval(1000))
        XCTAssertEqual(failed.codex.first?.failure, .providerUnavailable)
        XCTAssertEqual(failed.codex.first?.observation?.fetchedAt, good.codex.first?.observation?.fetchedAt)
        XCTAssertEqual(failed.codex.first?.observation?.rateLimits.sevenDay?.usedPercentage, 41)
    }

    func testRelocatedHomesAllReadSameRegistryRoots() async throws {
        let home = try directory()
        let claude = home.appendingPathComponent("moved-claude"), codex = home.appendingPathComponent("moved-codex"), hermesRoot = home.appendingPathComponent("moved-hermes"), xdg = home.appendingPathComponent("data")
        let jwt = try token()
        try write(["tokens": ["access_token": jwt, "id_token": jwt]], to: codex)
        try write(hermes(jwt), to: hermesRoot.appendingPathComponent("profiles/MixedCase"))
        try write(["openai": ["type": "oauth", "access": jwt]], to: xdg.appendingPathComponent("opencode"))
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let sources = SourceRegistry(environment: ["HOME": "/wrong", "CLAUDE_CONFIG_DIR": claude.path, "CODEX_HOME": codex.path, "HERMES_HOME": hermesRoot.path, "XDG_DATA_HOME": xdg.path], homeURL: home)
        let transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { root in
            XCTAssertEqual(root.standardizedFileURL.path, claude.standardizedFileURL.path)
            return Data(#"{"ok":true,"seven_day":{"utilization":10,"resets_at":"2099-01-05T00:00:00Z"}}"#.utf8)
        })
        let before = try Data(contentsOf: codex.appendingPathComponent("auth.json"))
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertEqual(result.codex.first?.sourceLabels.count, 3)
        XCTAssertEqual(result.claude.count, 1)
        XCTAssertEqual(try Data(contentsOf: codex.appendingPathComponent("auth.json")), before, "read only")
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
    }

    func testDistinctAccountsInOneHermesPoolAreNotDiscardedAsAmbiguous() async throws {
        let home = try directory()
        try write(["credential_pool": ["openai-codex": [
            ["access_token": try token(), "priority": 0, "last_status": "active"],
            ["access_token": try token("synthetic-account-b"), "priority": 1, "last_status": "active"]]]], to: home.appendingPathComponent(".hermes"))
        let sources = registry(home), transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 2)
        XCTAssertTrue(result.codex.allSatisfy { $0.observation != nil })
        XCTAssertEqual(Set(result.codex.map(\.label)).count, 2)
    }

    func testSameAccountRepeatedInOneGlobalPoolReadsOnlyOnceAndLeavesStoreUnchanged() async throws {
        let home = try directory(), jwt = try token()
        let root = home.appendingPathComponent(".hermes")
        try write(["credential_pool": ["openai-codex": [
            ["access_token": jwt, "priority": 1, "last_status": "active"],
            ["access_token": jwt, "priority": 0, "last_status": "active"]]]], to: root)
        let before = try Data(contentsOf: root.appendingPathComponent("auth.json"))
        let sources = registry(home), transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertEqual(result.codex.first?.label, "Hermes")
        XCTAssertNotNil(result.codex.first?.observation)
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("auth.json")), before)
    }

    func testPoolAccountIsReprovedAfterTransportAndCannotUseAnotherEntry() async throws {
        let home = try directory(), jwt = try token()
        let root = home.appendingPathComponent(".hermes")
        try write(hermes(jwt), to: root)
        let replacement = try JSONSerialization.data(withJSONObject: hermes(try token("synthetic-account-b")))
        let url = root.appendingPathComponent("auth.json"), sources = registry(home)
        let transport = Transport(onRequest: { try replacement.write(to: url, options: .atomic) })
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertNil(result.codex.first?.observation)
        XCTAssertEqual(result.codex.first?.failure, .signInRequired)
    }

    func testAccessTokenSubjectAndIDTokenAccountAreCompatibleClaims() async throws {
        let home = try directory()
        let body = try JSONSerialization.data(withJSONObject: ["sub": "synthetic-subject"]).base64EncodedString()
        let access = "synthetic.\(body).signature"
        try write(["tokens": ["access_token": access, "id_token": try token()]], to: home.appendingPathComponent(".codex"))
        let sources = registry(home)
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: Transport(), claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertNotNil(result.codex.first?.observation)
    }

    func registry(_ home: URL) -> SourceRegistry {
        SourceRegistry(environment: [:], homeURL: home)
    }

    func hermes(_ jwt: String) -> [String: Any] {
        ["credential_pool": ["openai-codex": [["access_token": jwt, "priority": 0, "last_status": "active"]]]]
    }

    func testGlobalHermesSignInWithoutAnyProfileOrDatabase() async throws {
        let home = try directory()
        try write(hermes(try token()), to: home.appendingPathComponent(".hermes"))
        let sources = registry(home)
        let transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertNotNil(result.codex.first?.observation)
        XCTAssertEqual(result.codex.first?.label, "Hermes")
    }

    func testSameAccountInStandaloneThreeProfilesProfileHomeAndOpenCodeReadsOnce() async throws {
        let home = try directory()
        let jwt = try token()
        try write(["tokens": ["access_token": jwt, "id_token": jwt]], to: home.appendingPathComponent(".codex"))
        for name in ["Alpha", "Beta", "Gamma"] {
            try write(hermes(jwt), to: home.appendingPathComponent(".hermes/profiles/\(name)"))
        }
        try write(["tokens": ["access_token": jwt, "id_token": jwt]], to: home.appendingPathComponent(".hermes/profiles/Alpha/home/.codex"))
        try write(["openai": ["type": "oauth", "access": jwt]], to: home.appendingPathComponent(".local/share/opencode"))
        let sources = registry(home)
        let transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertEqual(result.codex.first?.sourceLabels.count, 6)
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
    }

    func testDistinctAccountsHaveTwoShortLabels() async throws {
        let home = try directory()
        try write(hermes(try token()), to: home.appendingPathComponent(".hermes"))
        try write(["openai": ["type": "oauth", "access": try token("synthetic-account-b")]], to: home.appendingPathComponent(".local/share/opencode"))
        let sources = registry(home)
        let transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { _ in nil })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 2)
        XCTAssertEqual(Set(result.codex.map(\.label)), ["Hermes", "OpenCode"])
        XCTAssertTrue(result.codex.allSatisfy { !$0.label.contains("/") && $0.observation != nil })
    }

    func testNothingLiveClaudeMissingSessionsAndBrokenOtherSourcesDoNotGateLimits() async throws {
        let home = try directory()
        try write(hermes(try token()), to: home.appendingPathComponent(".hermes"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        // Malformed/locked database is deliberately not a quota prerequisite.
        try Data("not a database".utf8).write(to: home.appendingPathComponent(".hermes/state.db"))
        let sources = registry(home)
        let transport = Transport()
        let coordinator = await QuotaCoordinator(registry: { sources }, transport: transport, claudeProbe: { root in
            XCTAssertEqual(root, sources.primary(.claude).root)
            return Data(#"{"ok":true,"five_hour":{"utilization":12,"resets_at":"2099-01-01T00:00:00Z"},"seven_day":{"utilization":32,"resets_at":"2099-01-05T00:00:00Z"}}"#.utf8)
        })
        let result = await coordinator.refresh(now: Date())
        XCTAssertEqual(result.codex.count, 1)
        XCTAssertNotNil(result.codex.first?.observation)
        XCTAssertEqual(result.claude.count, 1)
        if case .observation(let limits) = result.claude.first?.result { XCTAssertEqual(limits.fiveHour?.usedPercentage, 12) }
        else { XCTFail("Claude API must run without sessions or projects directories") }
        // The coordinator has no display/window/row input. Repeated ticks are
        // throttled identically whether a view exists or not.
        _ = await coordinator.refresh(now: Date())
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/sessions").path))
    }
}
