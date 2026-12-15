import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

final class CollectorProviderDirectoryTests: XCTestCase {
    func testDirectoryUsesOnlyPublishedRowsOverTheSocket() throws {
        let hermes = CollectorSession(id: "private-id", provider: "hermes", displayName: "private-title",
            status: "working", model: "private-model", backendProvider: "openrouter", route: "private-route")
        let custom = CollectorSession(id: "other", provider: "opencode", status: "available",
            model: "openai/private-model", backendProvider: "https://private.invalid")
        let harness = try DaemonHarness(collectors: [
            FakeCollector(provider: "hermes", sessions: [hermes]),
            FakeCollector(provider: "opencode", sessions: [custom]),
            FakeCollector(provider: "codex", sessions: [DaemonHarness.session])
        ])
        defer { harness.close() }
        // Removing the synthetic file leaves only the in-memory snapshot.
        let file = harness.daemon.writer.stateURL
        try FileManager.default.removeItem(at: file)
        let answer = harness.cli(["providers", "directory"])
        XCTAssertEqual(answer.exit, .ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let result = try XCTUnwrap(ProviderDirectoryResult(json: answer.result))
        XCTAssertEqual(result.coverage, .available)
        XCTAssertEqual(result.activity.map(\.tool), [.codex, .hermes, .opencode])
        XCTAssertEqual(result.activity.map(\.backend), [.unknown, .openrouter, .unknown])
        XCTAssertFalse(String(describing: answer.object).contains("private"))
        XCTAssertEqual(result.accounts.filter { $0.state == .unsupported }.count, 6)
        let codex = try XCTUnwrap(result.accounts.first { $0.feature == .codexLimits })
        XCTAssertEqual(codex.source, .codexRollout)
        XCTAssertEqual(codex.state, .unknown)
        XCTAssertEqual(harness.cli(["providers"]).exit, .unavailable)
    }

    func testFailedReadersAndNoSnapshotAreNotAnEmptySuccess() throws {
        for collectors: [SessionCollector] in [[], [FakeCollector(provider: "claude", fails: true)]] {
            let harness = try DaemonHarness(collectors: collectors)
            defer { harness.close() }
            let answer = harness.cli(["providers", "directory"])
            XCTAssertEqual(answer.exit, .partial)
            let result = try XCTUnwrap(ProviderDirectoryResult(json: answer.result))
            XCTAssertEqual(result.coverage, collectors.isEmpty ? .unavailable : .partial)
            XCTAssertTrue(result.activity.isEmpty)
        }
    }

    func testRolloutAndUnrecognizedToolNeverImplySignIn() {
        let window = CollectorRateWindow(usagePercent: 20, reportedPercent: 20, resetsAt: Date(), observedAt: nil, isStale: false,
                                         source: "private")
        let state = CollectorState(machineName: "private", generatedAt: Date(), sessions: [
            .init(id: "private", provider: "private-tool", backendProvider: "google"),
            .init(id: "ended", provider: "antigravity", status: "dead")
        ], rateLimits: ["codex": .init(weekly: window, weeklyAccountFingerprint: "private")])
        let result = CollectorRouter.providerDirectory(state, writeFailed: true)
        XCTAssertEqual(result.coverage, .partial)
        XCTAssertTrue(result.activity.isEmpty)
        XCTAssertEqual(result.accounts.first { $0.feature == .codexLimits }?.state, .observed)
        XCTAssertFalse(String(describing: result.json).contains("private"))
        XCTAssertFalse(result.accounts.contains { $0.state == .signedIn })
    }
}
