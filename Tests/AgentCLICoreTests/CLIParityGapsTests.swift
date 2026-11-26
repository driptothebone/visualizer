import Foundation
import XCTest
@testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #200: the three parity gaps left after #192. `dashboard open` (Settings ›
/// Web dashboard › Open in browser), the model list's price source for a
/// model nobody named, and the tool-folder answer to a repeated set. The
/// app's own bindings (macOS only) are pinned by the Darwin RegressionTests
/// and exercised by `SourceFolderSettingAdapterTests` (PeerSessionViewTests).
final class CLIParityGapsTests: XCTestCase {
    private var root: URL!
    private var home: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vz200-parity-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - dashboard open

    final class Recording: ControlTransport {
        var sent: [(command: String, args: [String: Any])] = []
        var reply: ControlReply = .ok([:])
        func send(command: String, args: [String: Any]) -> ControlReply {
            sent.append((command, args))
            return reply
        }
    }

    private func run(_ words: [String], reply: ControlReply = .ok([:])) -> (outcome: VisualizerCLIOutcome, transport: Recording) {
        let transport = Recording()
        transport.reply = reply
        let local = VisualizerCLILocal(
            executablePath: { nil }, bundleInfo: { _ in nil }, openApplication: { _ in 0 }, sleep: { _ in },
            interfaceAddresses: { [] }, firewallEnabled: { nil }, isQuarantined: { _ in nil },
            stagingRoot: FileManager.default.temporaryDirectory, currentDirectory: FileManager.default.temporaryDirectory,
            homeDirectory: FileManager.default.temporaryDirectory)
        let context = VisualizerCLIContext(
            environment: ["PATH": "/usr/bin:/bin"], stdinIsTerminal: false, stdoutIsTerminal: false,
            readConfirmation: { "no" }, readHiddenSecret: { _ in nil },
            readStandardInput: { _ in Data() }, writePrompt: { _ in },
            transport: { _, _ in transport }, local: local)
        return (VisualizerCLI.run(words, context: context), transport)
    }

    func testDashboardOpenIsACommandTheAppAnswers() throws {
        let spec = try XCTUnwrap(VisualizerCommands.all.first { $0.id == "dashboard.open" })
        XCTAssertEqual(spec.words, ["dashboard", "open"])
        XCTAssertTrue(VisualizerCommands.routedIDs.contains("dashboard.open"), "the app's router answers it")
        XCTAssertFalse(VisualizerCommands.clientOnlyIDs.contains("dashboard.open"))
        XCTAssertTrue(VisualizerCLIResults.appResultType(for: "dashboard.open") == DashboardOpenResult.self)
        XCTAssertEqual(VisualizerCommands.match(["dashboard", "open"])?.spec.id, "dashboard.open")
        XCTAssertEqual(VisualizerCommands.match(["dashboard", "open", "--json"])?.consumed, 2)
        // The words that already existed keep their meaning.
        XCTAssertEqual(VisualizerCommands.match(["network", "dashboard", "on"])?.spec.fixedArgs["id"], "network.dashboard")
        XCTAssertEqual(VisualizerCommands.match(["launch"])?.spec.id, "app.launch")
    }

    func testDashboardOpenNeedsNoYesAndReachesTheAppOnce() throws {
        // The page is this Mac's own loopback page: it grants no access.
        XCTAssertFalse(VisualizerCommands.all.first { $0.id == "dashboard.open" }?.destructive ?? true)
        XCTAssertFalse(AppControlGate.sharesSecretOrGrantsAccess(command: "dashboard.open", args: [:]))
        XCTAssertNil(AppControlGate.confirmationFailure(command: "dashboard.open", args: [:]))

        let answer = DashboardOpenResult(opened: true, url: "http://127.0.0.1:8077/")
        let json = run(["dashboard", "open", "--json"], reply: .ok(answer.json))
        XCTAssertEqual(json.outcome.exit, .ok, json.outcome.stdout + json.outcome.stderr)
        XCTAssertEqual(json.transport.sent.map(\.command), ["dashboard.open"])
        XCTAssertNil(json.transport.sent.first?.args["confirmed"], "nothing to confirm")
        // The Darwin snapshot suite's envelope is what the real CLI prints.
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RegressionTests/Fixtures/agent-cli/envelopes/dashboard.open.json")
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? NSDictionary
        let printed = try JSONSerialization.jsonObject(with: Data(json.outcome.stdout.utf8)) as? NSDictionary
        XCTAssertNotNil(expected)
        XCTAssertEqual(printed, expected, json.outcome.stdout)
        let human = run(["dashboard", "open"], reply: .ok(answer.json))
        XCTAssertEqual(human.outcome.exit, .ok)
        XCTAssertTrue(human.outcome.stdout.contains("Opened the web dashboard (http://127.0.0.1:8077/)"), human.outcome.stdout)
        XCTAssertEqual(DashboardOpenResult(json: answer.json), answer)
        XCTAssertNil(DashboardOpenResult(json: ["opened": true]), "a reply without its url does not decode")
    }

    func testDashboardOpenSaysWhyWhenThereIsNothingToOpen() throws {
        XCTAssertNil(DashboardOpenRules.refusal(enabled: true, reachable: true), "a dashboard that answers opens")
        let off = try XCTUnwrap(DashboardOpenRules.refusal(enabled: false, reachable: false))
        XCTAssertEqual(off.code, "dashboard_off")
        XCTAssertEqual(off.exit, .refused)
        XCTAssertTrue(off.message.contains("visualizer network dashboard on --yes"), off.message)
        let starting = try XCTUnwrap(DashboardOpenRules.refusal(enabled: true, reachable: false))
        XCTAssertEqual(starting.code, "dashboard_not_ready")
        XCTAssertEqual(starting.exit, .unavailable)
        XCTAssertEqual(DashboardOpenRules.browserFailure.code, "browser_not_opened")
        XCTAssertEqual(DashboardOpenRules.browserFailure.exit, .failed)

        // The CLI passes the app's refusal through with its exit code.
        let refused = run(["dashboard", "open", "--json"], reply: .failure(off))
        XCTAssertEqual(refused.outcome.exit, .refused)
        XCTAssertTrue(refused.outcome.stdout.contains("dashboard_off"), refused.outcome.stdout)
    }

    func testTheDashboardGroupListsItsCommand() {
        let bare = run(["dashboard"])
        XCTAssertEqual(bare.outcome.exit, .usage)
        XCTAssertTrue(bare.transport.sent.isEmpty, "a bare group word sends nothing")
        XCTAssertTrue((bare.outcome.stdout + bare.outcome.stderr).contains("visualizer dashboard open"),
                      bare.outcome.stdout + bare.outcome.stderr)
        let junk = run(["dashboard", "zzjunk"])
        XCTAssertEqual(junk.outcome.exit, .usage)
        XCTAssertTrue(junk.transport.sent.isEmpty)
        XCTAssertTrue(VisualizerCommands.topLevelWords.contains("dashboard"))
        let help = run(["dashboard", "open", "--help"])
        XCTAssertEqual(help.outcome.exit, .ok)
        XCTAssertTrue(help.outcome.stdout.contains("default browser"), help.outcome.stdout)
        XCTAssertFalse(help.outcome.stdout.contains("Destructive: needs --yes"), "it deletes nothing")
        XCTAssertFalse(help.outcome.stdout.contains(AppControlGate.sharesSecretSentence), "it grants no access")
    }

    // MARK: - The model list's price source

    func testAModelNobodyNamedHasItsPublishedPriceWhenTheCatalogueListsIt() throws {
        let listed = try XCTUnwrap(["deepseek-flash"].first { SelfHostedModels.catalogueRow($0) != nil }
                                       ?? PricingProvenance.current.rows.first { $0.modelMatcher != "default" }?.modelMatcher,
                                   "the published catalogue lists a model")
        let unlisted = "vz200-model-no-catalogue-lists"
        XCTAssertNil(SelfHostedModels.catalogueRow(unlisted))
        try IsolatedDefaults.with("vz200-model-source") { defaults in
            let detected = [SelfHostedModels.DetectedModel(host: "server.local", model: listed, tokens: 10),
                            SelfHostedModels.DetectedModel(host: "server.local", model: unlisted, tokens: 5)]
            let rows = SelfHostedModelSettings.rows(detected: detected, defaults: defaults)
            let catalogued = try XCTUnwrap(rows.first { $0.model == listed })
            XCTAssertNil(catalogued.name, "nobody named it")
            XCTAssertEqual(catalogued.priceSource, "catalogue", "the owner prices it from the catalogue")
            XCTAssertEqual(catalogued.prices, ["", "", "", ""], "no prices of the person's own")
            XCTAssertEqual(try XCTUnwrap(rows.first { $0.model == unlisted }).priceSource, "none",
                           "a model the catalogue does not list stays unpriced")

            // A model whose own name is unlisted, named after a listed one:
            // the saved name decides, as in the owner.
            _ = try SelfHostedModelSettings.set(host: "http://server.local:8000", model: unlisted, name: listed,
                                                prices: ["", "", "", ""], defaults: defaults).get()
            XCTAssertEqual(SelfHostedModelSettings.rows(detected: detected, defaults: defaults)
                .first { $0.model == unlisted }?.priceSource, "catalogue")
        }
    }

    func testThePriceSourceAgreesWithTheOwnersResolution() throws {
        let listed = try XCTUnwrap(PricingProvenance.current.rows.first { $0.modelMatcher != "default" }?.modelMatcher)
        let unlisted = "vz200-model-no-catalogue-lists"
        let own = try SelfHostedModels.Configuration(name: "My model", prices: ["0.5", "1.5", "", ""])
        let namedOnly = try SelfHostedModels.Configuration(name: "My model", prices: ["", "", "", ""])
        let namedListed = try SelfHostedModels.Configuration(name: listed, prices: ["", "", "", ""])
        let cases: [(model: String, configuration: SelfHostedModels.Configuration?, source: String)] = [
            (listed, nil, "catalogue"), (unlisted, nil, "none"), (listed, own, "user"), (unlisted, own, "user"),
            (unlisted, namedOnly, "none"), (listed, namedOnly, "none"), (unlisted, namedListed, "catalogue"),
        ]
        let counts = UsageLedgerCounts(inputTokens: 1_000, outputTokens: 500, apiCallCount: 1)
        let provenance = ["catalogue": "catalogue", "user": "your price", "none": "no price"]
        for item in cases {
            let row = SelfHostedModelSettings.row(host: "server.local", model: item.model, configuration: item.configuration, tokens: nil)
            XCTAssertEqual(row.priceSource, item.source, "\(item.model) with \(String(describing: item.configuration?.name))")
            let owner = SelfHostedModels.resolve(detectedModel: item.model, configuration: item.configuration, counts: counts)
            XCTAssertEqual(provenance[row.priceSource], owner.provenance,
                           "the list says what the owner does for \(item.model) / \(String(describing: item.configuration?.name))")
        }
    }

    // MARK: - Tool folders: a repeated set

    func testARepeatedFolderSetAnswersUnchangedWhicheverWayItIsTyped() throws {
        let inHome = home.appendingPathComponent("tools/claude", isDirectory: true)
        let outside = root.appendingPathComponent("elsewhere/codex", isDirectory: true)
        for folder in [inHome, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try IsolatedDefaults.with("vz200-folder-change") { defaults in
            func change(_ id: String, _ value: String) throws -> (changed: Bool, warnings: [String]) {
                try XCTUnwrap(SourceFolderSettings.change(settingID: id, value: value, home: home, defaults: defaults)).get()
            }
            var answer = try change("sources.folder-claude", inHome.path)
            XCTAssertTrue(answer.changed)
            XCTAssertEqual(answer.warnings, [SourceFolderSettings.restartWarning])
            // What `settings list` shows is a label, never the typed full path.
            let label = SourceFolderSettings.value(try XCTUnwrap(SourceFolderSettings.kind(forSettingID: "sources.folder-claude")),
                                                   home: home, defaults: defaults)
            XCTAssertEqual(label, .string("~/tools/claude"))
            XCTAssertNotEqual(label, .string(inHome.path), "the label differs from the path, so it cannot decide `changed`")
            answer = try change("sources.folder-claude", inHome.path)
            XCTAssertFalse(answer.changed, "the same full path again is unchanged")
            XCTAssertEqual(answer.warnings, [])
            XCTAssertFalse(try change("sources.folder-claude", "~/tools/claude").changed, "the same folder typed as ~/…")
            XCTAssertFalse(try change("sources.folder-claude", inHome.path + "/").changed, "a trailing slash is the same folder")

            XCTAssertTrue(try change("sources.folder-codex", outside.path).changed)
            XCTAssertEqual(SourceFolderSettings.value(.codex, home: home, defaults: defaults), .string("codex"))
            XCTAssertFalse(try change("sources.folder-codex", outside.path).changed, "outside home, shown as its last component")

            XCTAssertTrue(try change("sources.folder-codex", "").changed, "empty is Reset")
            XCTAssertFalse(try change("sources.folder-codex", "").changed)

            guard case .failure(let failure)? = SourceFolderSettings.change(settingID: "sources.folder-hermes",
                                                                            value: root.appendingPathComponent("missing").path,
                                                                            home: home, defaults: defaults) else {
                return XCTFail("a missing folder is refused")
            }
            XCTAssertEqual(failure.code, "folder_not_found")
            XCTAssertNil(SourceFolderSettings.change(settingID: "display.theme", value: "standard", home: home, defaults: defaults),
                         "any other setting is not a folder")
        }
    }
}
