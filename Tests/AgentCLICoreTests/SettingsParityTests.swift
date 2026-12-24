import Foundation
import XCTest
@testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #192 parity: the persisted Settings values and actions that had no command
/// (first machine's name, tool folders, self-hosted model names and prices,
/// additional machines, retrying a saved key, Appearance Reset), through the
/// shared Core rules and the real CLI parser, help and renderer. The app-side
/// owners (macOS only) are pinned by the Darwin RegressionTests.
final class SettingsParityTests: XCTestCase {
    private var root: URL!
    private var home: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vz192-parity-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - The catalogue

    func testTheCatalogueHasTheNewSettings() {
        for id in ["network.other-mac.name", "sources.folder-claude", "sources.folder-codex", "sources.folder-hermes",
                   "sources.folder-opencode"] {
            XCTAssertNotNil(SettingsCatalog.spec(id), id)
        }
        XCTAssertEqual(SettingsCatalog.spec("network.other-mac.name")?.kind, .text)
        XCTAssertEqual(SettingsCatalog.spec("sources.folder-codex")?.kind, .folder)
        XCTAssertEqual(SettingsCatalog.spec("sources.folder-codex")?.page, "sources")
        XCTAssertTrue(SettingsCatalog.pages.contains("sources"))
        for kind in SourceRegistry.Kind.allCases {
            XCTAssertNotNil(SettingsCatalog.spec(SourceFolderSettings.settingID(kind)), "one folder setting per tool: \(kind)")
        }
        // No spec spells a private fragment (a dot before a tool's folder name).
        for spec in SettingsCatalog.all {
            for fragment in ReadOnlyPrivacyRules.forbiddenValueFragments {
                XCTAssertFalse(spec.id.lowercased().contains(fragment.lowercased()), spec.id)
            }
        }
    }

    func testTheNameSettingTakesAShortNameOrNothing() throws {
        let spec = try XCTUnwrap(SettingsCatalog.spec("network.other-mac.name"))
        XCTAssertEqual(SettingsCatalog.parse("  Office Mac ", for: spec), .success(.string("Office Mac")))
        XCTAssertEqual(SettingsCatalog.parse("", for: spec), .success(.string("")))
        for bad in [String(repeating: "x", count: PeerMachineName.maximumLength + 1), "two\nlines"] {
            guard case .failure(let failure) = SettingsCatalog.parse(bad, for: spec) else { return XCTFail("refuses \(bad.debugDescription)") }
            XCTAssertEqual(failure.code, "invalid_value")
        }
    }

    // MARK: - Tool folders

    func testAToolFolderIsSetThroughTheFolderPickersOwnKeyAndReset() throws {
        try IsolatedDefaults.with("vz192-folders") { defaults in
            let folder = root.appendingPathComponent("elsewhere/claude", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            XCTAssertEqual(SourceFolderSettings.defaultsKey(.claude), "sources.claude.root", "the key SourceRegistryCache reads")
            XCTAssertEqual(SourceFolderSettings.value(.claude, home: home, defaults: defaults), .string(""))

            XCTAssertEqual(SourceFolderSettings.set(.claude, path: folder.path, home: home, defaults: defaults), .success(true))
            XCTAssertEqual(defaults.string(forKey: "sources.claude.root"), folder.standardizedFileURL.path)
            XCTAssertEqual(SourceFolderSettings.set(.claude, path: folder.path, home: home, defaults: defaults), .success(false),
                           "safe to repeat")
            // A path outside the home folder shows only its last component.
            XCTAssertEqual(SourceFolderSettings.value(.claude, home: home, defaults: defaults), .string("claude"))

            // `~/…` expands against the home folder and shows as `~/…`.
            let inHome = home.appendingPathComponent("tools/codex", isDirectory: true)
            try FileManager.default.createDirectory(at: inHome, withIntermediateDirectories: true)
            XCTAssertEqual(SourceFolderSettings.set(.codex, path: "~/tools/codex", home: home, defaults: defaults), .success(true))
            XCTAssertEqual(SourceFolderSettings.value(.codex, home: home, defaults: defaults), .string("~/tools/codex"))

            // Empty puts detection back (the Reset button's removeObject).
            XCTAssertEqual(SourceFolderSettings.set(.claude, path: "", home: home, defaults: defaults), .success(true))
            XCTAssertNil(defaults.object(forKey: "sources.claude.root"))
            XCTAssertEqual(SourceFolderSettings.set(.claude, path: "", home: home, defaults: defaults), .success(false))
            XCTAssertNotNil(defaults.object(forKey: "sources.codex.root"), "only the named tool changed")
        }
    }

    func testAToolFolderMustBeAnExistingFolder() throws {
        try IsolatedDefaults.with("vz192-folders-bad") { defaults in
            let file = root.appendingPathComponent("a-file")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
            for (path, code) in [("relative/path", "invalid_value"), (root.appendingPathComponent("missing").path, "folder_not_found"),
                                 (file.path, "folder_not_found"), ("/tmp/a\nb", "invalid_value")] {
                guard case .failure(let failure) = SourceFolderSettings.set(.hermes, path: path, home: home, defaults: defaults) else {
                    return XCTFail("refuses \(path.debugDescription)")
                }
                XCTAssertEqual(failure.code, code, path)
                XCTAssertFalse(failure.message.contains(root.path), "an error never prints a private path: \(failure.message)")
            }
            XCTAssertNil(defaults.object(forKey: "sources.hermes.root"), "nothing was stored")
        }
    }

    // MARK: - Self-hosted model names and prices

    func testAModelNameAndPricesAreSavedListedAndRemoved() throws {
        try IsolatedDefaults.with("vz192-models") { defaults in
            let host = "http://server.local:8000"
            let saved = try XCTUnwrap(SelfHostedModelSettings.set(host: host, model: "default", name: "My model",
                                                                  prices: ["0.5", "1.5", "", "0.1"], defaults: defaults).get())
            XCTAssertTrue(saved.changed)
            XCTAssertEqual(saved.row.host, "server.local")
            XCTAssertEqual(saved.row.prices, ["0.5", "1.5", "", "0.1"])
            XCTAssertEqual(saved.row.priceSource, "user")
            XCTAssertEqual(SelfHostedModels.configuration(host: host, model: "default", defaults: defaults)?.name, "My model",
                           "saved by the owner the Settings page saves with")

            let again = try XCTUnwrap(SelfHostedModelSettings.set(host: host, model: "default", name: "My model",
                                                                  prices: ["0.5", "1.5", "", "0.1"], defaults: defaults).get())
            XCTAssertFalse(again.changed, "safe to repeat")

            // A model the server reported but nobody named is listed too.
            let detected = [SelfHostedModels.DetectedModel(host: "server.local", model: "default", tokens: 1200),
                            SelfHostedModels.DetectedModel(host: "server.local", model: "other", tokens: 5)]
            let rows = SelfHostedModelSettings.rows(detected: detected, defaults: defaults)
            XCTAssertEqual(rows.map(\.model), ["default", "other"])
            XCTAssertEqual(rows[0].name, "My model")
            XCTAssertEqual(rows[0].tokens, 1200)
            XCTAssertNil(rows[1].name)
            XCTAssertEqual(rows[1].priceSource, "none")
            XCTAssertEqual(SelfHostedModelSettings.rows(detected: [], defaults: defaults).map(\.model), ["default"],
                           "a named model that is not seen now is still listed")

            let removed = try XCTUnwrap(SelfHostedModelSettings.remove(host: host, model: "default", defaults: defaults).get())
            XCTAssertTrue(removed.changed)
            XCTAssertNil(SelfHostedModels.configuration(host: host, model: "default", defaults: defaults))
            XCTAssertFalse(try XCTUnwrap(SelfHostedModelSettings.remove(host: host, model: "default", defaults: defaults).get()).changed)
        }
    }

    func testModelNamesAndPricesAreValidatedLikeTheWindow() throws {
        try IsolatedDefaults.with("vz192-models-bad") { defaults in
            let host = "http://server.local:8000"
            for (h, model, name, prices) in [
                ("https://example.com", "m", "n", ["", "", "", ""]),          // not a private host
                (host, "", "n", ["", "", "", ""]),                              // no model
                (host, "m", "", ["", "", "", ""]),                              // no name
                (host, "m", "n", ["-1", "", "", ""]),                           // negative price
                (host, "m", "n", ["1000001", "", "", ""]),                      // above the bound
                (host, "m", "n", ["1.1234567", "", "", ""]),                    // seven decimal places
                (host, "m", "n", ["abc", "", "", ""]),
            ] {
                guard case .failure(let failure) = SelfHostedModelSettings.set(host: h, model: model, name: name, prices: prices, defaults: defaults) else {
                    return XCTFail("refuses \(h) \(model) \(name) \(prices)")
                }
                XCTAssertEqual(failure.code, "invalid_value")
                XCTAssertEqual(failure.exit, .usage)
            }
            XCTAssertTrue(SelfHostedModels.configurations(defaults: defaults).isEmpty, "nothing was stored")
        }
    }

    // MARK: - The commands, through the real parser and renderer

    final class Recording: ControlTransport {
        var sent: [(command: String, args: [String: Any])] = []
        var reply: ControlReply = .ok([:])
        func send(command: String, args: [String: Any]) -> ControlReply {
            sent.append((command, args))
            return reply
        }
    }

    private func run(_ words: [String], reply: [String: Any] = [:], stdin: String? = nil) -> (outcome: VisualizerCLIOutcome, transport: Recording) {
        let transport = Recording()
        transport.reply = .ok(reply)
        let local = VisualizerCLILocal(
            executablePath: { nil }, bundleInfo: { _ in nil }, openApplication: { _ in 0 }, sleep: { _ in },
            interfaceAddresses: { [] }, firewallEnabled: { nil }, isQuarantined: { _ in nil },
            stagingRoot: FileManager.default.temporaryDirectory, currentDirectory: FileManager.default.temporaryDirectory,
            homeDirectory: FileManager.default.temporaryDirectory)
        let context = VisualizerCLIContext(
            environment: ["PATH": "/usr/bin:/bin"], stdinIsTerminal: false, stdoutIsTerminal: false,
            readConfirmation: { "no" }, readHiddenSecret: { _ in nil },
            readStandardInput: { _ in Data((stdin ?? "").utf8) }, writePrompt: { _ in },
            transport: { _, _ in transport }, local: local)
        return (VisualizerCLI.run(words, context: context), transport)
    }

    func testEveryNewCommandIsInTheTableAndRouted() {
        let ids = ["peer.machines.list", "peer.machines.add", "peer.machines.remove", "peer.machines.set", "peer.key.retry",
                   "display.reset", "names.models.list", "names.models.set", "names.models.remove"]
        for id in ids {
            XCTAssertTrue(VisualizerCommands.routedIDs.contains(id), id)
            XCTAssertNotNil(VisualizerCLIResults.appResultType(for: id), "\(id) has a typed answer")
        }
        for (words, id) in [(["peer", "machines"], "peer.machines.list"), (["peer", "machines", "list"], "peer.machines.list"),
                            (["names", "models"], "names.models.list"), (["names", "models", "list"], "names.models.list"),
                            (["peer", "key", "retry"], "peer.key.retry"), (["display", "reset"], "display.reset")] {
            XCTAssertEqual(VisualizerCommands.match(words)?.spec.id, id, words.joined(separator: " "))
        }
        // The older spellings keep their meaning.
        XCTAssertEqual(VisualizerCommands.match(["peer"])?.spec.id, "peer.status")
        XCTAssertEqual(VisualizerCommands.match(["names"])?.spec.id, "names.list")
        XCTAssertEqual(VisualizerCommands.match(["names", "set"])?.spec.id, "names.set")
    }

    func testDestructiveAndSecretGatesCoverTheNewCommands() {
        // Destructive: --yes, with exit 4 and nothing sent without it.
        for words in [["peer", "machines", "remove", "m0123456789ab"], ["display", "reset"], ["peer", "key", "remove", "--machine", "m0123456789ab"]] {
            let result = run(words + ["--json"])
            XCTAssertEqual(result.outcome.exit, .refused, words.joined(separator: " "))
            XCTAssertTrue(result.transport.sent.isEmpty, words.joined(separator: " "))
            let confirmed = run(words + ["--json", "--yes"])
            XCTAssertEqual(confirmed.transport.sent.count, 1, words.joined(separator: " "))
            XCTAssertEqual(confirmed.transport.sent.first?.args["confirmed"] as? Bool, true)
        }
        // An added machine's key is a secret like the first machine's: --yes first, and no secret read before it.
        let refused = run(["peer", "key", "set", "--machine", "m0123456789ab", "--json"], stdin: "secret-from-stdin-0000000000")
        XCTAssertEqual(refused.outcome.exit, .refused)
        XCTAssertTrue(refused.transport.sent.isEmpty)
        let accepted = run(["peer", "key", "set", "--machine", "m0123456789ab", "--yes", "--json"], stdin: "secret-from-stdin-0000000000")
        XCTAssertEqual(accepted.transport.sent.first?.command, "peer.key.set")
        XCTAssertEqual(accepted.transport.sent.first?.args["machine"] as? String, "m0123456789ab")
        // Read-only, harmless or already-approved actions need none.
        for words in [["peer", "machines"], ["peer", "machines", "add"], ["peer", "machines", "set", "m0123456789ab", "--name", "X"],
                      ["peer", "key", "retry"], ["peer", "key", "retry", "--machine", "m0123456789ab"], ["names", "models"],
                      ["names", "models", "set", "http://server.local:8000", "default", "My model", "--input", "0.5"],
                      ["names", "models", "remove", "http://server.local:8000", "default"],
                      ["peer", "address", "--machine", "m0123456789ab", "--lan", "192.168.1.20"]] {
            let result = run(words + ["--json"])
            XCTAssertEqual(result.outcome.exit, .ok, words.joined(separator: " "))
            XCTAssertEqual(result.transport.sent.count, 1, words.joined(separator: " "))
        }
    }

    func testRequestsCarryTheirArguments() {
        var sent = run(["peer", "machines", "set", "m0123456789ab", "--name", "", "--view", "off", "--json"]).transport.sent.first
        XCTAssertEqual(sent?.command, "peer.machines.set")
        XCTAssertEqual(sent?.args["id"] as? String, "m0123456789ab")
        XCTAssertEqual(sent?.args["name"] as? String, "", "an empty name clears it")
        XCTAssertEqual(sent?.args["view"] as? String, "off")

        sent = run(["names", "models", "set", "http://server.local:8000", "default", "My model", "--input", "0.5", "--cache-write", "0.1", "--json"]).transport.sent.first
        XCTAssertEqual(sent?.command, "names.models.set")
        XCTAssertEqual(sent?.args["host"] as? String, "http://server.local:8000")
        XCTAssertEqual(sent?.args["model"] as? String, "default")
        XCTAssertEqual(sent?.args["name"] as? String, "My model")
        XCTAssertEqual(sent?.args["input"] as? String, "0.5")
        XCTAssertEqual(sent?.args["cache-write"] as? String, "0.1")
        XCTAssertNil(sent?.args["output"], "an absent price is not sent")

        sent = run(["settings", "set", "sources.folder-claude", "~/work/claude", "--json"]).transport.sent.first
        XCTAssertEqual(sent?.command, "settings.set")
        XCTAssertEqual(sent?.args["id"] as? String, "sources.folder-claude")
        sent = run(["settings", "set", "network.other-mac.name", "Office Mac", "--json"]).transport.sent.first
        XCTAssertEqual(sent?.args["value"] as? String, "Office Mac")
        // The CLI itself refuses what the catalogue refuses, before sending.
        let bad = run(["settings", "set", "sources.folder-claude", "relative/path", "--json"])
        XCTAssertEqual(bad.outcome.exit, .usage)
        XCTAssertTrue(bad.transport.sent.isEmpty)
    }

    func testTheAnswersDecodeAndRender() {
        let machine = PeerMachineRow(id: "m0123456789ab", name: "Linux server", localName: "Linux server", enabled: true,
                                     lanAddress: "192.168.1.20", tailscaleAddress: "", keyStored: true, keyStatus: "ready",
                                     connection: "live")
        let first = PeerMachineRow(id: "first", name: "Other machine", localName: "", enabled: false, lanAddress: "",
                                   tailscaleAddress: "", keyStored: false, keyStatus: "missing", connection: nil)
        let list = PeerMachinesResult(machines: [first, machine], changed: false)
        XCTAssertEqual(PeerMachinesResult(json: list.json), list)
        let text = run(["peer", "machines"], reply: list.json).outcome.stdout
        XCTAssertTrue(text.contains("m0123456789ab") && text.contains("Linux server") && text.contains("192.168.1.20"), text)
        XCTAssertFalse(text.contains("secret"), "never a key")
        var blocked = machine
        blocked.keyStatus = "approval_needed"
        blocked.connection = "key_approval_needed"
        let denied = PeerMachinesResult(machines: [first, blocked], changed: false)
        XCTAssertEqual(PeerMachinesResult(json: denied.json), denied)
        let report = run(["peer", "machines"], reply: denied.json).outcome.stdout
        XCTAssertTrue(report.contains("key_approval_needed"), report)
        XCTAssertFalse(report.contains("unreachable"), report)
        let removed = run(["peer", "machines", "remove", "m0123456789ab", "--yes"],
                          reply: PeerMachinesResult(machines: [first], changed: true, machine: "m0123456789ab").json).outcome.stdout
        XCTAssertTrue(removed.contains("Removed m0123456789ab"), removed)

        let retry = PeerKeyRetryResult(machine: nil, stored: true, readStatus: "approval_needed", ready: false, problem: nil)
        XCTAssertEqual(PeerKeyRetryResult(json: retry.json), retry)
        XCTAssertTrue(run(["peer", "key", "retry"], reply: retry.json).outcome.stdout.contains("Keychain Access"))
        let ready = PeerKeyRetryResult(machine: "m0123456789ab", stored: true, readStatus: "ready", ready: true, problem: nil)
        XCTAssertTrue(run(["peer", "key", "retry", "--machine", "m0123456789ab"], reply: ready.json).outcome.stdout.contains("ready"))

        XCTAssertEqual(DisplayResetResult(json: DisplayResetResult(changed: true).json), DisplayResetResult(changed: true))
        XCTAssertTrue(run(["display", "reset", "--yes"], reply: ["changed": true]).outcome.stdout.contains("defaults"))
        XCTAssertEqual(run(["display", "reset", "--sections", "--yes", "--json"]).transport.sent.first?.args["sections"] as? Bool, true,
                       "--sections reaches the app as a flag")

        let row = SelfHostedModelRow(host: "server.local", model: "default", name: "My model", prices: ["0.5", "1.5", "", ""],
                                     priceSource: "user", tokens: 1200)
        XCTAssertEqual(SelfHostedModelRow(json: row.json), row)
        let models = ModelNamesResult(models: [row])
        XCTAssertEqual(ModelNamesResult(json: models.json), models)
        let listText = run(["names", "models"], reply: models.json).outcome.stdout
        XCTAssertTrue(listText.contains("My model") && listText.contains("0.5 / 1.5 / — / —"), listText)
        let change = ModelNameChangeResult(host: "server.local", modelID: "default", model: row, changed: true)
        XCTAssertEqual(ModelNameChangeResult(json: change.json), change)
        XCTAssertTrue(run(["names", "models", "set", "http://server.local:8000", "default", "My model"], reply: change.json)
                        .outcome.stdout.contains("is named \"My model\""))

        // The first machine's answers stay as they were; an added machine's carry its id.
        XCTAssertNil(PeerKeyResult(stored: true, changed: true).json["machine"])
        XCTAssertEqual(PeerKeyResult(json: PeerKeyResult(stored: true, changed: true, machine: "m0123456789ab").json)?.machine, "m0123456789ab")
        XCTAssertNil(PeerAddressResult(lanAddress: "", tailscaleAddress: "", changed: false).json["machine"])
    }

    func testHelpAndTheCommandTableDescribeTheNewCommands() {
        for words in [["peer", "machines", "set"], ["peer", "key", "retry"], ["display", "reset"], ["names", "models", "set"],
                      ["peer", "address"], ["peer", "key", "set"]] {
            let outcome = VisualizerCLI.run(words + ["--help"], context: Self.helpContext())
            XCTAssertEqual(outcome.exit, .ok, words.joined(separator: " "))
        }
        let help = VisualizerCLI.run(["peer", "key", "set", "--help"], context: Self.helpContext()).stdout
        XCTAssertTrue(help.contains("--machine"), help)
        XCTAssertTrue(help.contains(AppControlGate.sharesSecretSentence), "an added machine's key shares a secret, like the first's")
        let reset = VisualizerCLI.run(["display", "reset", "--help"], context: Self.helpContext()).stdout
        XCTAssertTrue(reset.contains("--yes"), reset)
    }

    private static func helpContext() -> VisualizerCLIContext {
        let local = VisualizerCLILocal(
            executablePath: { nil }, bundleInfo: { _ in nil }, openApplication: { _ in 0 }, sleep: { _ in },
            interfaceAddresses: { [] }, firewallEnabled: { nil }, isQuarantined: { _ in nil },
            stagingRoot: FileManager.default.temporaryDirectory, currentDirectory: FileManager.default.temporaryDirectory,
            homeDirectory: FileManager.default.temporaryDirectory)
        return VisualizerCLIContext(
            environment: ["PATH": "/usr/bin:/bin"], stdinIsTerminal: false, stdoutIsTerminal: false,
            readConfirmation: { "no" }, readHiddenSecret: { _ in nil }, readStandardInput: { _ in Data() },
            writePrompt: { _ in }, transport: { _, _ in Recording() }, local: local)
    }
}
