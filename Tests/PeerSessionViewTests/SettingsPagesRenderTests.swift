import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// #209: every settings page at the settings window's page width (the window
/// is a fixed 520 points; the sidebar leaves `SettingsLayout.pageWidth`), in
/// Standard light and Retro dark, with every disclosure open. Synthetic
/// values only: no scanner, reader, Keychain item, listener, ledger or real
/// preference is created. With `VISUALIZER_RENDER_DIR` set (CI does), each
/// page is written as `settings-<language>-<theme>-<page>.png`. The French
/// pass runs the same test in a child `xctest` with `-AppleLanguages (fr)`,
/// because the app resolves its strings in the process language.
@MainActor
final class SettingsPagesRenderTests: XCTestCase {
    private static let languageVariable = "VISUALIZER_SETTINGS_RENDER_LANGUAGE"

    private var language: String {
        Bundle.preferredLocalizations(from: VisualizerLocalization.bundle.localizations).first ?? "en"
    }

    private func outputDirectory() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["VISUALIZER_RENDER_DIR"] else { return nil }
        let output = URL(fileURLWithPath: path).standardizedFileURL
        let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
        guard output.path.hasPrefix(scratch.path + "/") else { return nil }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    // MARK: Rendering

    private static let margin: CGFloat = 24

    /// Lays the page out at `width` inside plain margins and returns the
    /// picture. A child that does not fit draws into the margins, which
    /// `assertNothingOverflows` catches.
    private func render<V: View>(_ name: String, theme: VisualTheme, defaults: UserDefaults,
                                 width: CGFloat = SettingsLayout.pageWidth, _ content: V) throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let scheme: ColorScheme = theme == .standard ? .light : .dark
        let pageBackground: Color = theme == .standard ? Color(red: 0.93, green: 0.93, blue: 0.94) : .black
        let page = content
            .environment(\.settingsDisclosuresExpanded, true)
            .frame(width: width, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, SettingsLayout.pagePadding)
            .background(pageBackground)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, scheme)
            .defaultAppStorage(defaults)
        let canvas = page
            .padding(.horizontal, Self.margin)
            .background(Color.white)
        let total = width + Self.margin * 2
        let host = NSHostingView(rootView: canvas)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: total, height: 1200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: theme == .standard ? .aqua : .darkAqua)
        defer { window.contentView = nil; window.close() }
        window.contentView = host // Never shown or activated.
        host.setFrameSize(NSSize(width: total, height: 1200))
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        let height = host.fittingSize.height
        XCTAssertGreaterThan(height, 40, name)
        host.setFrameSize(NSSize(width: total, height: height))
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        assertNothingOverflows(bitmap, name: "\(language) \(theme.rawValue) \(name)")
        if let output = try outputDirectory() {
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: output.appendingPathComponent("settings-\(language)-\(theme.rawValue)-\(name).png"))
        }
    }

    /// The margins stay white: nothing on the page is wider than the page.
    private func assertNothingOverflows(_ bitmap: NSBitmapImageRep, name: String) {
        let scale = CGFloat(bitmap.pixelsWide) / bitmap.size.width
        let inset = Int((Self.margin - 2) * scale)
        var offenders = 0
        var rows: [Int] = []
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in Array(0..<inset) + Array((bitmap.pixelsWide - inset)..<bitmap.pixelsWide) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.redComponent < 0.97 || color.greenComponent < 0.97 || color.blueComponent < 0.97 {
                    offenders += 1
                    if rows.last != y { rows.append(y) }
                }
            }
        }
        let place = rows.isEmpty ? "" : " at y \(Int(CGFloat(rows[0]) / scale))-\(Int(CGFloat(rows[rows.count - 1]) / scale)) of \(Int(bitmap.size.height))"
        XCTAssertEqual(offenders, 0, "\(name): something is wider than the settings page\(place)")
    }

    // MARK: Fixtures

    private func page(_ raw: String) -> ProviderPage { ProviderPage(rawValue: raw)! }
    private func kind(_ raw: String) -> SourceRegistry.Kind { SourceRegistry.Kind(rawValue: raw)! }

    private func folder(_ raw: String, label: String, path: String, health: String, canChoose: Bool = true,
                        custom: Bool = false) -> ProviderFolderLine {
        ProviderFolderLine(id: "\(raw)-\(label)", kind: kind(raw), label: label, path: path, health: health,
                           canChoose: canChoose, isCustom: custom)
    }

    /// The list's limit reading, in the same words as `ProviderReadings.limits`.
    private func limits(_ fiveHour: Int, _ weekly: Int) -> String {
        VisualizerLocalization.format("5-hour %@", VisualizerLocalization.argument("\(fiveHour)%")) + " · "
            + VisualizerLocalization.format("weekly %@", VisualizerLocalization.argument("\(weekly)%"))
    }

    private func providerRows() -> [ProviderListRow] {
        let observations: [ProviderDirectory.Observation] =
            Array(repeating: .init(tool: SessionProvider(rawValue: "claude")!, recordedBackend: nil), count: 14)
            + Array(repeating: .init(tool: .codex, recordedBackend: nil), count: 6)
            + Array(repeating: .init(tool: .opencode, recordedBackend: "openrouter"), count: 3)
        let directory = ProviderDirectoryResult(coverage: .available, observations: observations,
            accounts: ProviderDirectory.macAccounts(claude: .observed, codex: .observed, glm: .disabled, kimi: .unsupported,
                                                    nous: .signedOut, deepSeek: .unavailable, openRouter: .stored))
        let accounts = directory.accounts.map { ProviderAccountPresentation(account: $0) }
        return ProviderListRow.rows(directory: directory, accounts: accounts,
                                    folders: [kind("hermes"): .found, .codex: .found, kind("claude"): .found],
                                    readings: [page("claude"): limits(42, 18), .codex: limits(7, 61), .openRouter: "$14.20"])
    }

    private func providerPages(_ defaults: UserDefaults) -> [(String, ProviderPageModel)] {
        let on = Binding.constant(true)
        let off = Binding.constant(false)
        var claude = ProviderPageModel(page: page("claude"), status: SettingsStatus(text: "Limits read", tone: .good))
        claude.limitBars = [ProviderToggle(title: "5-hour limit", isOn: on), ProviderToggle(title: "Weekly limit", isOn: on),
                            ProviderToggle(title: "Fable 5 weekly limit", isOn: off)]
        claude.folders = [folder("claude", label: "Claude", path: "/Volumes/Fixture/data/claude-data", health: "Found"),
                          folder("claude", label: "Claude · T3 Code · fixture-instance",
                                 path: "/Volumes/Fixture/data/t3/providers/fixture-instance", health: "Found", canChoose: false)]
        claude.activity = [ProviderActivityLine(backend: "Anthropic", sessions: 14)]
        claude.guide = [ProviderGuide.hiddenBars]

        var hermes = ProviderPageModel(page: page("hermes"), status: SettingsStatus(text: "In use", tone: .good))
        hermes.folders = [folder("hermes", label: "Hermes", path: "/Volumes/Fixture/data/hermes-data", health: "Found", custom: true)]
        hermes.profiles = ["fixture-builder", "fixture-research-assistant-with-a-long-name", "fixture-reviewer", "fixture-writer"]
            .enumerated().map { ProviderProfileLine(name: $1, health: ProviderFolderLine.healthText($0 == 3 ? .missing : .found)) }
        hermes.activity = [ProviderActivityLine(backend: "OpenAI Codex", sessions: 9),
                           ProviderActivityLine(backend: "OpenRouter", sessions: 4),
                           ProviderActivityLine(backend: "Unknown", sessions: 1)]
        hermes.guide = [ProviderGuide.greyHermesRow]

        let deepSeekAccount = ProviderAccountPresentation(account: ProviderDirectory.macAccounts(
            claude: .observed, codex: .observed, glm: .disabled, kimi: .disabled, nous: .signedOut,
            deepSeek: .unavailable, openRouter: .stored)[5])
        var deepSeek = ProviderPageModel(page: .deepSeek, status: deepSeekAccount.status, guidance: deepSeekAccount.guidance)
        deepSeek.balances = [ProviderBalanceLine(title: "DeepSeek balance", amount: "$31.75")]
        deepSeek.key = ProviderKeyState(placeholder: "DeepSeek API key", saved: true, blocked: true, canRetry: true,
                                        keychainItem: DeepSeekCredentialStore.service, refreshing: false,
                                        message: nil, messageIsSuccess: false)
        deepSeek.spending = ProviderSpendingLimit(route: "deepseek", monthlyLimit: "$50.00", spend: VisualizerLocalization.format("%@ this month", "$12.40"), error: nil)
        deepSeek.guide = [ProviderGuide.keychainApproval]

        var openRouter = ProviderPageModel(page: .openRouter, status: SettingsStatus(text: "Key saved", tone: .off))
        openRouter.balances = [ProviderBalanceLine(title: "OpenRouter balance", amount: "$14.20")]
        openRouter.key = ProviderKeyState(placeholder: "OpenRouter management key", saved: true, blocked: false, canRetry: false,
                                          keychainItem: nil, refreshing: false, message: nil, messageIsSuccess: false)
        openRouter.spending = ProviderSpendingLimit(route: "openrouter", monthlyLimit: nil, spend: nil, error: nil)
        openRouter.keyProfiles = ["fixture-builder", "fixture-reviewer", "fixture-writer"]
        openRouter.guide = [ProviderGuide.openRouterKey]

        var glm = ProviderPageModel(page: .glm, status: SettingsStatus(text: "Disabled", tone: .off))
        glm.connector = ProviderConnector(accepted: false, disclosure: GLMQuotaDisclosure.activation, isOn: off)

        var nous = ProviderPageModel(page: .nous, status: SettingsStatus(text: "Not signed in", tone: .off))
        nous.limitBars = [ProviderToggle(title: "Usage-window limits", isOn: on)]
        nous.nous = ProviderNousState(showSignIn: true, signInOpen: true, checking: false, message: nil)

        var codex = ProviderPageModel(page: .codex, status: SettingsStatus(text: "Limits read", tone: .good))
        codex.limitBars = [ProviderToggle(title: "5-hour limit", isOn: on), ProviderToggle(title: "Weekly limit", isOn: off)]
        codex.folders = [folder("codex", label: "Codex", path: "/Volumes/Fixture/data/codex-data", health: "Not found")]
        codex.activity = [ProviderActivityLine(backend: "OpenAI", sessions: 6)]
        codex.guide = [ProviderGuide.hiddenBars]
        return [("claude", claude), ("codex", codex), ("hermes", hermes), ("deepseek", deepSeek),
                ("openrouter", openRouter), ("glm", glm), ("nous", nous)]
    }

    /// About thirty profiles in a few projects, some unassigned, two archived.
    private func projectFixture(_ defaults: UserDefaults) throws -> (profiles: [String], repositories: [String], found: Set<String>) {
        let repositories = ["fixture-app", "fixture-website", "fixture-data-pipeline-with-a-long-repository-name", "fixture-tools"]
        let preferences = UsageProjectPreferences(defaults: defaults)
        try preferences.createGroup("fixture-suite", repositories: ["fixture-app", "fixture-website"])
        var profiles: [String] = []
        let plan: [(String?, Int)] = [("fixture-app", 9), ("fixture-website", 6),
                                      ("fixture-data-pipeline-with-a-long-repository-name", 5),
                                      ("fixture-suite", 3), (nil, 6)]
        for (project, count) in plan {
            for index in 1...count {
                let profile = "\(project ?? "unassigned")-agent-\(index)"
                profiles.append(profile)
                if let project {
                    try preferences.assign(profile, to: project, knownRepositories: repositories)
                }
            }
        }
        profiles += ["fixture-old-profile", "fixture-retired-profile"]
        for profile in ["fixture-old-profile", "fixture-retired-profile"] {
            try UsageProfileArchive.setArchived(profile, archived: true, defaults: defaults)
        }
        let found = Set(profiles.enumerated().filter { $0.offset % 7 != 3 }.map(\.element))
        return (profiles, repositories, found)
    }

    // MARK: The pages

    func testEveryPageInBothThemes() throws {
        for theme in [VisualTheme.standard, .retro] {
            let defaults = isolatedDefaults("settings-pages")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)

            try render("appearance", theme: theme, defaults: defaults, DisplaySettingsView())
            try render("providers", theme: theme, defaults: defaults,
                       ProviderDirectoryView(rows: providerRows()) { _ in XCTFail("rendering opens no page") })
            for (name, model) in providerPages(defaults) {
                try render("provider-\(name)", theme: theme, defaults: defaults,
                           ProviderPageView(model: model, actions: ProviderPageActions()))
            }

            let projects = try projectFixture(defaults)
            try render("projects", theme: theme, defaults: defaults,
                       ProjectSettingsEditor(profiles: projects.profiles, repositories: projects.repositories,
                                             foundProfiles: projects.found, defaults: defaults))
            try render("notifications", theme: theme, defaults: defaults, NotificationSettingsView())

            let services = try FixtureConnectionServices(defaults: defaults)
            defer { services.remove() }
            defaults.set(true, forKey: "peerStateEnabled")
            defaults.set("100.64.0.42", forKey: "peerStateAddress")
            defaults.set("Fixture Studio", forKey: PeerMachineName.defaultsKey)
            let configuration = URLSessionConfiguration.ephemeral
            let primary = PeerStateClient(defaults: defaults, configuration: configuration, automaticallyPoll: false)
            let peers = PeerConnections(primary: primary, defaults: defaults, configuration: configuration,
                                        automaticallyPoll: false,
                                        credentialStore: { _ in CachedSecretStore(backend: MultiPeerMemorySecret()) })
            let added = try XCTUnwrap(peers.addMachine())
            added.client.setLocalName("Fixture Linux box")
            let pages: [(String, ConnectionPage?)] = [
                ("connections", nil), ("connections-machine", .machine(PeerConnectionList.primaryID)),
                ("connections-added-machine", .machine(added.id)), ("connections-share", .shareThisMac),
                ("connections-dashboard", .webDashboard), ("connections-blob-world", .blobWorld),
                ("connections-agent-access", .agentAccess), ("connections-keys", .accessKeys),
                ("connections-self-hosted", .selfHostedNames),
            ]
            for (name, initial) in pages {
                try render(name, theme: theme, defaults: defaults,
                           ConnectionsSettingsView(services: services, peer: primary, peers: peers,
                                                   initialPage: initial, readsLocalState: false))
            }

            let achievement = BlobWorldAchievement(date: Date(timeIntervalSince1970: 1_793_000_000), sessionID: "fixture-session",
                                                   sessionName: "Fixture refactor session", provider: "codex", count: 3)
            try render("storage", theme: theme, defaults: defaults,
                       StorageSettingsPage(storageBytes: 123_456_789, backupCount: 2, busy: false, message: nil, error: nil,
                                           recheck: .constant(.standard), achievements: [achievement],
                                           clear: {}, restore: {}, download: {}, pickImport: {}, dropImport: { _ in }))

            let registry = SourceRegistry(environment: [:], homeURL: URL(fileURLWithPath: "/Volumes/Fixture/home"),
                                          health: { $0.lastPathComponent.hasPrefix("open") ? .missing : .found },
                                          profileNames: { _ in ["fixture-builder", "fixture-reviewer"] },
                                          fileExists: { _ in true }, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
            try render("diagnostics", theme: theme, defaults: defaults,
                       DiagnosticsSettingsView(quotaSources: [("Claude", VisualizerLocalization.text("Claude sessions on this Mac")),
                                                              ("Codex", VisualizerLocalization.text("Codex sessions on this Mac"))],
                                               pricing: PricingHealthMonitor(defaults: defaults), sources: registry.sources))
        }
    }

    /// The same pages in French. The app reads the process language, so a
    /// child `xctest` runs the English test with `-AppleLanguages (fr)`.
    func testEveryPageInFrench() throws {
        guard ProcessInfo.processInfo.environment[Self.languageVariable] == nil else { return }
        XCTAssertEqual(language, "en", "the parent pass renders English")
        let xctest = Process()
        xctest.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        let bundle = Bundle(for: Self.self).bundleURL
        xctest.arguments = ["xctest", "-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR",
                            "-XCTest", "PeerSessionViewTests.SettingsPagesRenderTests/testEveryPageInBothThemes", bundle.path]
        var environment = ProcessInfo.processInfo.environment
        environment[Self.languageVariable] = "fr"
        xctest.environment = environment
        let output = Pipe()
        xctest.standardOutput = output
        xctest.standardError = output
        try xctest.run()
        let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        xctest.waitUntilExit()
        XCTAssertEqual(xctest.terminationStatus, 0, String(log.suffix(4000)))
        XCTAssertTrue(log.contains("SettingsPagesRenderTests"), String(log.suffix(2000)))
    }
}

/// Connections' services with fixed values: no listener, no Keychain, no
/// command-line link. Keys live in a real key list in a temporary folder.
@MainActor
private final class FixtureConnectionServices: ConnectionSettingsServices {
    private let folder: URL
    private let store: AccessKeyStore
    let commandLineTool: CommandLineToolCoordinator

    init(defaults: UserDefaults) throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("visualizer-settings-render-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = AccessKeyStore(directory: folder)
        commandLineTool = CommandLineToolCoordinator(defaults: defaults)
        _ = try store.create(name: "fixture-phone", scopes: [.dashboard], expiresAt: nil)
        _ = try store.create(name: "fixture-laptop", scopes: [.peer], expiresAt: Date(timeIntervalSinceNow: 30 * 86_400))
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    var accessKeysRevision = 0
    var accessKeySummaries: [AccessKeySummary] { store.list() }
    var accessKeyRecoveryNote: String? { nil }
    func createAccessKey(name: String, scopes: [AccessKeyScope], expiresAt: Date?) throws -> AccessKeyCreated {
        try store.create(name: name, scopes: scopes, expiresAt: expiresAt)
    }
    func revokeAccessKey(name: String) throws -> AccessKeyRevocation { try store.revokeIfNeeded(name: name) }
    func renameAccessKey(from old: String, to new: String) throws -> AccessKeySummary { try store.rename(from: old, to: new) }
    func validAccessKeyCount(for scope: AccessKeyScope) -> Int { store.validKeyCount(for: scope) }
    var requireKeyOnThisMac = false
    func setRequireKeyOnThisMac(_ on: Bool) -> [AccessKeyScope] { [] }

    var dashboardEnabled = true
    var dashboardReachable = true
    var dashboardFailure: String? { nil }
    var dashboardRemoteURLs: [ListenerURL] { [ListenerURL(network: .tailscale, url: URL(string: "http://100.64.0.17:8077")!)] }
    var dashboardNetwork = DashboardNetworkSettings(lan: false, tailscale: true, requireKeyOnLAN: false, requireKeyOnTailscale: true)
    var dashboardNetworkFailure: String? { nil }
    var dashboardAddresses: [String] { ["100.64.0.17"] }
    func dashboardNetworkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus {
        scope == .tailscale
            ? ListenerNetworkStatus(network: .tailscale, wanted: true, addresses: ["100.64.0.17"], closedReason: nil)
            : ListenerNetworkStatus(network: scope, wanted: false, addresses: [], closedReason: .switchOff)
    }
    func toggleDashboard() {}
    func openDashboardInBrowser() -> Bool { false }
    func setDashboardLAN(_ enabled: Bool) {}
    func setDashboardRequireKeyOnLAN(_ enabled: Bool) {}
    func setDashboardTailscale(_ enabled: Bool) {}
    func setDashboardRequireKeyOnTailscale(_ enabled: Bool) {}

    var blobWorldEnabled = true
    var blobWorldReachable = true
    var blobWorldFailure: String? { nil }
    var blobWorldPort: Int { 7777 }
    var peerBlobsEnabled = false
    func toggleBlobWorld() {}
    func togglePeerBlobs() {}

    var peerNetwork = PeerNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: false)
    var peerServingActive = true
    var peerServingFailure: String? { nil }
    var peerNetworkFailure: String? { nil }
    var peerShareSessionNames = false
    func peerNetworkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus {
        scope == .tailscale
            ? ListenerNetworkStatus(network: .tailscale, wanted: true, addresses: ["100.64.0.17"], closedReason: nil)
            : ListenerNetworkStatus(network: scope, wanted: true, addresses: ["192.168.1.20"], closedReason: nil)
    }
    func setPeerLAN(_ enabled: Bool) {}
    func setPeerRequireKeyOnLAN(_ enabled: Bool) {}
    func setPeerTailscale(_ enabled: Bool) {}
    func setPeerRequireKeyOnTailscale(_ enabled: Bool) {}
    func setPeerShareSessionNames(_ on: Bool) {}
    func setPeerServing(_ on: Bool) {}

    var peerTokenStored = true
    var peerTokenError: String? { nil }
    var peerTokenReadStatus: PeerCredentialRecovery.Status { .ready }
    func savePeerToken(_ text: String) -> Bool { false }
    func removePeerToken() -> Bool { false }
    func retrySavedPeerToken() -> Bool { false }
}
