import Foundation
import XCTest
@testable import ClaudeVisualizerCore

/// #192: a command that hands out or accepts a secret, or grants access, runs
/// only with `--yes`. Without it the CLI refuses (exit 4) before it reads a
/// secret or asks the app anything, even in a terminal, and the app refuses
/// a request that arrives without the confirmation.
final class SecretCommandsNeedYesTests: XCTestCase {
    /// Records what reached the "app" and answers ok.
    final class RecordingTransport: ControlTransport {
        var sent: [(command: String, args: [String: Any])] = []
        func send(command: String, args: [String: Any]) -> ControlReply {
            sent.append((command, args))
            return .ok([:])
        }
    }

    private var transport = RecordingTransport()
    private var stdinReads = 0
    private var prompts = 0

    private func context(terminal: Bool) -> VisualizerCLIContext {
        let local = VisualizerCLILocal(
            executablePath: { nil }, bundleInfo: { _ in nil }, openApplication: { _ in 0 }, sleep: { _ in },
            interfaceAddresses: { [] }, firewallEnabled: { nil }, isQuarantined: { _ in nil },
            stagingRoot: FileManager.default.temporaryDirectory, currentDirectory: FileManager.default.temporaryDirectory,
            homeDirectory: FileManager.default.temporaryDirectory)
        return VisualizerCLIContext(
            environment: ["PATH": "/usr/bin:/bin"], stdinIsTerminal: terminal, stdoutIsTerminal: terminal,
            readConfirmation: { [unowned self] in self.prompts += 1; return "yes" },
            readHiddenSecret: { [unowned self] _ in self.prompts += 1; return "typed-secret-value" },
            readStandardInput: { [unowned self] _ in self.stdinReads += 1; return Data("piped-secret-value\n".utf8) },
            writePrompt: { _ in },
            transport: { [unowned self] _, _ in self.transport }, local: local)
    }

    /// Every spelling that shares a secret or opens access.
    static let gated: [[String]] = [
        ["keys", "create", "phone", "--scope", "dashboard"],
        ["keys", "create", "laptop", "--scope", "peer", "--expires", "30d"],
        ["peer", "key", "set"],
        ["peer", "key", "set", "--from-file", "/nonexistent/key.txt"],
        ["providers", "key", "set", "deepseek"],
        ["providers", "key", "set", "openrouter"],
        ["network", "dashboard", "on"],
        ["network", "dashboard", "lan", "on"],
        ["network", "dashboard", "tailscale", "on"],
        ["network", "other-machines", "on"],
        ["network", "other-mac", "lan", "on"],
        ["network", "other-machines", "tailscale", "on"],
        ["peer", "on"],
        ["network", "blob-world", "on"],
        ["settings", "set", "network.blob-world", "on"],
        ["settings", "set", "network.blob-world", "yes"],
        ["settings", "set", "network.blob-world.other-mac-blobs", "on"],
        ["settings", "reset", "network.blob-world.other-mac-blobs"],
        ["network", "dashboard", "lan-require-key", "off"],
        ["network", "dashboard", "tailscale-require-key", "off"],
        ["network", "other-machines", "lan-require-key", "off"],
        ["network", "other-machines", "tailscale-require-key", "off"],
        ["network", "require-key", "off"],
        ["settings", "set", "network.dashboard.lan", "on"],
        ["settings", "set", "network.require-key-on-this-mac", "no"],
        ["settings", "reset", "network.require-key-on-this-mac"],
        ["settings", "reset", "--page", "network"],
    ]

    func testEachRefusesWithoutYesInATerminalAndInJSON() {
        for words in Self.gated {
            for json in [false, true] {
                for terminal in [true, false] {
                    transport = RecordingTransport()
                    stdinReads = 0
                    prompts = 0
                    let outcome = VisualizerCLI.run(words + (json ? ["--json"] : []), context: context(terminal: terminal))
                    let line = words.joined(separator: " ") + (json ? " --json" : "") + (terminal ? " (terminal)" : "")
                    XCTAssertEqual(outcome.exit, .refused, "\(line) exits 4")
                    XCTAssertTrue((outcome.stdout + outcome.stderr).contains(AppControlGate.sharesSecretSentence),
                                  "\(line) says why: \(outcome.stdout) \(outcome.stderr)")
                    XCTAssertTrue((outcome.stdout + outcome.stderr).contains("--yes"), "\(line) names --yes")
                    XCTAssertTrue(transport.sent.isEmpty, "\(line) asks the app nothing")
                    XCTAssertEqual(stdinReads, 0, "\(line) reads no secret")
                    XCTAssertEqual(prompts, 0, "\(line) never prompts, not even in a terminal")
                    if json {
                        let object = (try? JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))) as? [String: Any]
                        let error = object?["error"] as? [String: Any]
                        XCTAssertEqual(error?["code"] as? String, ControlClientError.confirmationRequired, line)
                        XCTAssertEqual(error?["exit"] as? Int, 4, line)
                    }
                }
            }
        }
    }

    func testWithYesTheRequestCarriesTheConfirmation() {
        for words in Self.gated where !words.contains("--from-file") {
            transport = RecordingTransport()
            let outcome = VisualizerCLI.run(words + ["--yes", "--json"], context: context(terminal: false))
            let line = words.joined(separator: " ")
            XCTAssertEqual(transport.sent.count, 1, "\(line) --yes reaches the app: \(outcome.stdout)")
            XCTAssertEqual(transport.sent.first?.args["confirmed"] as? Bool, true, "\(line) sends confirmed")
            if let args = transport.sent.first?.args, let command = transport.sent.first?.command {
                XCTAssertNil(AppControlGate.confirmationFailure(command: command, args: args), "\(line): the app accepts it")
            }
        }
    }

    func testTheSecretArrivesOnlyAfterYes() {
        transport = RecordingTransport()
        _ = VisualizerCLI.run(["peer", "key", "set", "--yes", "--json"], context: context(terminal: false))
        XCTAssertEqual(stdinReads, 1)
        XCTAssertEqual(transport.sent.first?.args["secret"] as? String, "piped-secret-value",
                       "piped over standard input, so it can come straight from another machine")
    }

    func testTheClosingDirectionNeedsNoYes() {
        for words: [String] in [["network", "dashboard", "lan", "off"], ["network", "require-key", "on"],
                                ["peer", "off"], ["settings", "set", "network.dashboard.tailscale", "off"],
                                ["network", "blob-world", "off"], ["settings", "set", "network.blob-world", "off"],
                                ["settings", "set", "network.blob-world.other-mac-blobs", "off"],
                                ["settings", "reset", "network.blob-world"],
                                ["network", "other-machines", "lan-require-key", "on"], ["keys", "list"],
                                ["settings", "reset", "network.dashboard.lan"]] {
            transport = RecordingTransport()
            let outcome = VisualizerCLI.run(words + ["--json"], context: context(terminal: false))
            XCTAssertEqual(outcome.exit, .ok, words.joined(separator: " "))
            XCTAssertEqual(transport.sent.count, 1, words.joined(separator: " "))
        }
    }

    func testTheAppRefusesARequestWithoutTheConfirmation() {
        let requests: [(String, [String: Any])] = [
            ("keys.create", ["name": "phone", "scope": ["dashboard"]]),
            ("peer.key.set", ["secret": "x"]),
            ("providers.key.set", ["provider": "deepseek", "secret": "x"]),
            ("settings.set", ["id": "network.dashboard.lan", "value": "on"]),
            ("settings.set", ["id": "network.require-key-on-this-mac", "value": "off"]),
            ("settings.reset", ["id": "network.other-mac.lan-require-key"]),
            ("settings.set", ["id": "network.blob-world", "value": "on"]),
            ("settings.set", ["id": "network.blob-world.other-mac-blobs", "value": "true"]),
            ("settings.reset", ["id": "network.blob-world.other-mac-blobs"]),
        ]
        for (command, args) in requests {
            let failure = AppControlGate.confirmationFailure(command: command, args: args)
            XCTAssertEqual(failure?.code, ControlClientError.confirmationRequired, command)
            XCTAssertEqual(failure?.exit, .refused, command)
            XCTAssertTrue(failure?.message.contains(AppControlGate.sharesSecretSentence) == true, command)
            var confirmed = args
            confirmed["confirmed"] = true
            XCTAssertNil(AppControlGate.confirmationFailure(command: command, args: confirmed), command)
        }
        XCTAssertNil(AppControlGate.confirmationFailure(command: "settings.set", args: ["id": "network.dashboard.lan", "value": "off"]))
        for off in ["network.blob-world", "network.blob-world.other-mac-blobs"] {
            XCTAssertNil(AppControlGate.confirmationFailure(command: "settings.set", args: ["id": off, "value": "off"]), off)
        }
        XCTAssertNil(AppControlGate.confirmationFailure(command: "settings.reset", args: ["id": "network.blob-world"]))
        XCTAssertNil(AppControlGate.confirmationFailure(command: "keys.list", args: [:]))
    }

    func testHelpSaysSoForEachCommand() {
        for words in [["keys", "create"], ["peer", "key", "set"], ["providers", "key", "set"],
                      ["network", "dashboard", "lan"], ["network", "blob-world"], ["network", "require-key"], ["settings", "set"]] {
            let outcome = VisualizerCLI.run(words + ["--help"], context: context(terminal: false))
            XCTAssertEqual(outcome.exit, .ok)
            XCTAssertTrue(outcome.stdout.contains(AppControlGate.sharesSecretSentence),
                          "\(words.joined(separator: " ")) --help: \(outcome.stdout)")
        }
        let blobHelp = VisualizerCLI.run(["network", "blob-world", "--help"], context: context(terminal: false)).stdout
        XCTAssertTrue(blobHelp.contains("any program on this Mac, with no key") && blobHelp.contains("Turning it on needs --yes"), blobHelp)
        let settingHelp = VisualizerCLI.run(["settings", "set", "--help"], context: context(terminal: false)).stdout
        XCTAssertTrue(settingHelp.contains("network.blob-world on") && settingHelp.contains("network.blob-world.other-mac-blobs on"), settingHelp)
        let table = VisualizerCLIRender.commandsDocument()
        let commands = table["commands"] as? [[String: Any]] ?? []
        let shares = Set(commands.filter { $0["sharesSecret"] as? Bool == true }.compactMap { $0["id"] as? String })
        XCTAssertEqual(shares, ["keys.create", "peer.key.set", "providers.key.set"])
        XCTAssertTrue(commands.contains { ($0["words"] as? [String]) == ["network", "require-key"] && $0["grantsAccessWhen"] as? String == "off" })
        XCTAssertTrue(commands.contains { ($0["words"] as? [String]) == ["network", "dashboard", "lan"] && $0["grantsAccessWhen"] as? String == "on" })
        XCTAssertTrue(commands.contains { ($0["words"] as? [String]) == ["network", "blob-world"] && $0["grantsAccessWhen"] as? String == "on" })
    }

    func testKeyHintsCarryYes() {
        XCTAssertTrue(AccessKeyHints.privateFileCommand(scope: "peer").contains("--scope peer --yes > "))
    }
}
