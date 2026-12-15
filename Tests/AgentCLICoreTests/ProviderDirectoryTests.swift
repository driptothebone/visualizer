import Foundation
import XCTest
@testable import ClaudeVisualizerCore

final class ProviderDirectoryTests: XCTestCase {
    private typealias State = ProviderDirectory.State

    func testActivityIsGroupedIndependentlyOfAccountReaders() throws {
        let accounts = ProviderDirectory.macAccounts(claude: .observed, codex: .unknown, glm: .disabled,
            kimi: .authenticationRequired, nous: .unknown, deepSeek: .stored, openRouter: .missing)
        let result = ProviderDirectoryResult(coverage: .available, observations: [
            .init(tool: .opencode, recordedBackend: nil),
            .init(tool: .hermes, recordedBackend: "openrouter")
        ], accounts: accounts)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RegressionTests/Fixtures/agent-cli/envelopes/providers.directory.json")
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        let json = try XCTUnwrap(envelope["result"] as? [String: Any])
        XCTAssertEqual(ProviderDirectoryResult(json: json), result)
        let human = try XCTUnwrap(VisualizerCLIRender.human(commandID: "providers.directory", result: json,
            style: .init(now: Date(), timeZone: .current)))
        for label in ["hermes", "openrouter", "unknown", "Tool-managed sign-in", "OpenCode key (opt-in)",
                      "Dedicated Hermes sign-in", "Saved API key", "Saved management key", "authentication required"] {
            XCTAssertTrue(human.contains(label))
        }
        XCTAssertFalse(human.contains("signed in"))
        XCTAssertEqual(VisualizerCommands.match(["providers", "directory"])?.spec.id, "providers.directory")
        XCTAssertEqual(VisualizerCommands.match(["providers"])?.spec.id, "providers.list")
        XCTAssertTrue(VisualizerCLIResults.appResultType(for: "providers.directory") == ProviderDirectoryResult.self)
    }

    func testCustomAndAmbiguousBackendsAreNeverEchoed() throws {
        let inputs: [String?] = [nil, "", "custom-private", "openai/private", "https://private.invalid",
                                 "OpenAI", "openai ", "openai\nprivate", "claude", "hermes"]
        let observations = inputs.map { ProviderDirectory.Observation(tool: .hermes, recordedBackend: $0) }
        let result = ProviderDirectoryResult(coverage: .available, observations: observations + [
            .init(tool: .hermes, recordedBackend: "openai"),
            .init(tool: .opencode, recordedBackend: "openai"),
            .init(tool: .antigravity, recordedBackend: nil)
        ], accounts: [])
        XCTAssertEqual(result.activity.map(\.backend), [.unknown, .openai, .unknown, .openai])
        XCTAssertEqual(result.activity.map(\.sessions), [1, 1, inputs.count, 1])
        let bytes = try JSONSerialization.data(withJSONObject: result.json)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private"))
        var malformed = result.json
        for key in ["backend", "tool", "sessions"] {
            var row = result.activity[0].json
            row[key] = "custom-private"
            malformed["activity"] = [row]
            XCTAssertNil(ProviderDirectoryResult(json: malformed))
        }
    }

    func testReaderVerdictsStayDistinct() {
        func claude(_ failure: ClaudeQuotaReadFailure?) -> State {
            .claude(.init(failureCode: failure, attemptedAt: Date()))
        }
        XCTAssertEqual(State.claude(nil), .unknown)
        XCTAssertEqual(claude(nil), .observed)
        XCTAssertEqual(claude(.absent), .missing)
        XCTAssertEqual(claude(.expired), .expired)
        XCTAssertEqual(claude(.timeout), .unavailable)
        XCTAssertEqual(claude(.accessBlocked), .unavailable)
        let hidden = SubscriptionConnectorToggles(connectorEnabled: true, displayEnabled: false, disclosureAccepted: true)
        XCTAssertEqual(State.openCode(nil, receipt: nil), .unknown)
        XCTAssertEqual(State.openCode(.defaults, receipt: .fresh), .disabled)
        XCTAssertEqual(State.openCode(hidden, receipt: nil), .unknown)
        XCTAssertEqual(State.openCode(hidden, receipt: .fresh), .observed)
        XCTAssertEqual(State.openCode(hidden, receipt: .unsupported), .unsupported)
        XCTAssertEqual(State.openCode(hidden, receipt: .authenticationRequired), .authenticationRequired)
        let refused = HermesCodexQuotaReader.AccountResult(accountFingerprint: "private", label: "private",
            sourceLabels: ["private"], observation: nil, failure: .signInRequired)
        let ambiguous = HermesCodexQuotaReader.AccountResult(accountFingerprint: "other", label: "other",
            sourceLabels: [], observation: nil, failure: .ambiguousAccount)
        XCTAssertEqual(State.codex([]), .unknown)
        XCTAssertEqual(State.codex([refused]), .authenticationRequired)
        XCTAssertEqual(State.codex([refused, ambiguous]), .unknown)
    }
}
