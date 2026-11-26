import XCTest
import ClaudeVisualizerCore

@testable import ClaudeVisualizer

final class SourceRegistryTests: XCTestCase {
    func testRelocatedCodexChildUsesRegistryHomeAndTrustBoundary() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("codex-root-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = SourceRegistry(environment: ["CODEX_HOME": root.appendingPathComponent("relocated").path], homeURL: root)
        let binary = registry.primary(.codex).root.appendingPathComponent("packages/standalone/current/bin/codex")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("synthetic executable, never launched".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        XCTAssertTrue(CodexProcessIdentityRules.isTrustedExecutablePath(binary.path, homeDirectory: root.path, codexHome: registry.primary(.codex).root.path))
        let spec = try XCTUnwrap(QuotaProcessBridge.boundedStdioSpec(executable: binary.path, arguments: [], homeDirectory: root.path, codexHome: registry.primary(.codex).root.path))
        XCTAssertEqual(spec.environment["CODEX_HOME"], registry.primary(.codex).root.path)
    }

    func testOverridesEnvironmentProfileHomesAndHealth() {
        let home = URL(fileURLWithPath: "/synthetic/account")
        let registry = SourceRegistry(environment: ["HOME": "/wrong", "CLAUDE_CONFIG_DIR": "/moved/claude", "CODEX_HOME": "/moved/codex", "HERMES_HOME": "/moved/hermes", "XDG_DATA_HOME": "/moved/data"], homeURL: home,
            overrides: [.codex: URL(fileURLWithPath: "/chosen/codex")],
            health: { $0.path.contains("opencode") ? .permissionDenied : .found },
            profileNames: { _ in ["MixedCase", "other"] })
        XCTAssertEqual(registry.primary(.claude).root.path, "/moved/claude")
        XCTAssertEqual(registry.primary(.codex).root.path, "/chosen/codex")
        XCTAssertEqual(registry.primary(.hermes).root.path, "/moved/hermes")
        XCTAssertEqual(registry.primary(.opencode).root.path, "/moved/data/opencode")
        XCTAssertEqual(registry.primary(.opencode).health, .permissionDenied)
        XCTAssertTrue(registry.sources.contains { $0.profileName == "MixedCase" && $0.root.path == "/moved/hermes/profiles/MixedCase" })
        XCTAssertTrue(registry.sources.contains { $0.kind == .codex && $0.root.path == "/moved/hermes/profiles/MixedCase/home/.codex" })
        XCTAssertTrue(registry.sources.contains { $0.kind == .claude && $0.claudeIdentityURL?.path == "/moved/hermes/profiles/MixedCase/home/.claude.json" })
        XCTAssertEqual(registry.sources.count, 12)
    }

    func testMixedCaseGatewayIdentityIsNotLowercased() {
        let process = HermesSessionRules.GatewayProcessObservation(pid: 123, executablePath: "/usr/bin/python3", arguments: ["-m", "hermes_cli.main", "--profile", "MixedCase", "gateway", "run"])
        XCTAssertEqual(HermesSessionRules.runningGatewayProfiles(from: [process], knownProfiles: ["MixedCase"]), ["MixedCase"])
    }

    func testConventionalDefaultsDoNotTrustHOME() {
        let registry = SourceRegistry(environment: ["HOME": "/wrong"], homeURL: URL(fileURLWithPath: "/synthetic/account"), health: { _ in .missing }, profileNames: { _ in [] })
        XCTAssertEqual(registry.primary(.claude).root.path, "/synthetic/account/.claude")
        XCTAssertEqual(registry.primary(.codex).root.path, "/synthetic/account/.codex")
        XCTAssertEqual(registry.primary(.hermes).root.path, "/synthetic/account/.hermes")
        XCTAssertEqual(registry.primary(.opencode).root.path, "/synthetic/account/.local/share/opencode")
        XCTAssertEqual(registry.primary(.claude).claudeIdentityURL?.path, "/synthetic/account/.claude.json")
    }
}
