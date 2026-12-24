import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) @testable import TicToolsTheme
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

    private func splitLimitReaders(now: Date) -> String {
        func window(_ age: TimeInterval) -> PeerRateWindow {
            .init(reportedPercent: 15, resetsAt: now.addingTimeInterval(3600),
                  observedAt: now.addingTimeInterval(-age), isStale: false)
        }
        let first = PeerRateLimits(fiveHour: window(15), weekly: window(90), weeklyAccountFingerprint: "one")
        let second = PeerRateLimits(fiveHour: window(75), weekly: window(10), weeklyAccountFingerprint: "one")
        let other = PeerRateLimits(weekly: window(1), weeklyAccountFingerprint: "two")
        let group = PeerRules.quotaGroups(local: nil, fingerprint: "one",
            linked: [("Separate", other), ("Desk", first), ("Laptop", second)], now: now)
        return DiagnosticsSettingsView.quotaSourceText(group.primary, localWeekly: "Local", now: now)
    }

    func testDiagnosticsNamesTheReaderOfEachLimitOnASharedAccount() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let lines = splitLimitReaders(now: now).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(try XCTUnwrap(lines.first).hasPrefix(VisualizerLocalization.text("5-hour") + " · Desk · "))
        XCTAssertTrue(try XCTUnwrap(lines.last).hasPrefix(VisualizerLocalization.text("Weekly") + " · Laptop · "))
        XCTAssertEqual(DiagnosticsSettingsView.quotaSourceText(nil, now: now), VisualizerLocalization.text("No reading yet"))
    }

    #if DEBUG
    /// Exercise the actual SwiftUI control in a private, invisible test window.
    /// Events go straight to that window and never to the system event queue.
    func testRetryButtonShowsAResultOnBothMachinePages() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for theme in [VisualTheme.standard, .retro] {
            let defaults = isolatedDefaults("settings-peer-retry")
            let services = try FixtureConnectionServices(defaults: defaults)
            defer { services.remove() }
            services.peerTokenReadStatus = .approvalNeeded
            let item = PeerRetryFixture()
            MultiPeerFixtureProtocol.reset()
            defer { MultiPeerFixtureProtocol.reset() }
            MultiPeerFixtureProtocol.protectedHosts = ["100.64.0.41", "100.64.0.42"]
            defaults.set(true, forKey: "peerStateEnabled")
            defaults.set("100.64.0.41", forKey: "peerStateAddress")
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MultiPeerFixtureProtocol.self]
            let primary = PeerStateClient(defaults: defaults, configuration: config, automaticallyPoll: false)
            primary.credentialProblemProvider = { ("key_approval_needed", "Fixture item") }
            primary.fetchNow()
            let peers = PeerConnections(primary: primary, defaults: defaults, configuration: config,
                                        automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: item) })
            let added = try XCTUnwrap(peers.addMachine())
            added.client.setLocalName("Fixture Linux box")
            added.client.setAddress("100.64.0.42")
            if !added.client.enabled { added.client.toggle() }
            defer { primary.stop(); added.client.stop() }
            for id in [primary.connectionID, added.id] {
                var retryFrame: CGRect?
                let page = ConnectionsSettingsView(services: services, peer: primary, peers: peers,
                                                   initialPage: .machine(id), readsLocalState: false)
                    .frame(width: SettingsLayout.pageWidth)
                    .background(theme == .standard ? Color(red: 0.93, green: 0.93, blue: 0.94) : Color.black)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                    .environment(\.colorScheme, theme == .standard ? .light : .dark)
                    .onPreferenceChange(PeerKeyRetryRow.ButtonFrame.self) { retryFrame = $0 }
                    .defaultAppStorage(defaults)
                let host = NSHostingView(rootView: page)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsLayout.pageWidth, height: 850),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: theme == .standard ? .aqua : .darkAqua)
                defer { window.contentView = nil; window.close() }
                window.contentView = host
                // AppKit only routes mouse events to an ordered window.
                // Keep the fixture transparent, off screen and inactive.
                window.alphaValue = 0
                window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                window.orderBack(nil)
                func settle() {
                    host.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
                }
                settle()
                XCTAssertEqual((id == added.id ? added.client : primary).dashboardSnapshot.status, "key_approval_needed")
                let before = host.fittingSize.height
                func click(_ attempt: Int) throws {
                    let frame = try XCTUnwrap(retryFrame)
                    let target = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: target, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, eventNumber: attempt, clickCount: 1, pressure: 1))
                        guard event.window === window else { return XCTFail("Wrong window") }
                        NSApp.sendEvent(event)
                        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                    }
                    settle()
                }
                for attempt in 1...2 {
                    try click(attempt)
                    XCTAssertGreaterThan(host.fittingSize.height, before)
                    XCTAssertEqual(item.reads, id == added.id ? 1 + attempt : 1)
                    XCTAssertEqual(services.peerRetryCount, id == added.id ? 2 : attempt)
                }
                if id == added.id {
                    if let output = try outputDirectory() {
                        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        try png.write(to: output.appendingPathComponent("settings-\(language)-\(theme.rawValue)-connections-retry-clicked.png"))
                    }
                    item.status = .ready
                    try click(3)
                    XCTAssertEqual(added.tokenReadStatus, .ready)
                    XCTAssertNil(retryFrame, "The recovered key no longer needs a retry button")
                }
            }
        }
    }
    #endif

    func testEveryPageInBothThemes() throws {
        let dashboardKeys = language == "fr"
            ? ["Aucune clé du tableau web · Gérer…", "1 clé du tableau web · Gérer…", "2 clés du tableau web · Gérer…"]
            : ["No dashboard keys · Manage…", "1 dashboard key · Manage…", "2 dashboard keys · Manage…"]
        let peerKeys = language == "fr"
            ? ["Aucune clé · Gérer…", "1 clé · Gérer…", "2 clés · Gérer…"]
            : ["No keys · Manage…", "1 key · Manage…", "2 keys · Manage…"]
        XCTAssertEqual((0...2).map { ConnectionKeyNotes.manageText(count: $0, scope: .dashboard) }, dashboardKeys)
        XCTAssertEqual((0...2).map { ConnectionKeyNotes.manageText(count: $0, scope: .peer) }, peerKeys)
        for theme in [VisualTheme.standard, .retro] {
            let defaults = isolatedDefaults("settings-pages")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)

            try render("appearance", theme: theme, defaults: defaults, DisplaySettingsView())
            let kit = isolatedDefaults("appearance-kit")
            kit.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            kit.set(AccentChoice.system.rawValue, forKey: AccentChoice.defaultsKey)
            try render("appearance-system-accent", theme: theme, defaults: kit,
                       AppearanceSettingsSection().localized(in: VisualizerLocalization.bundle)
                           .environment(\.ticToolsReduceMotionOverride, true))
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
            for client in [primary, added.client] {
                if !client.enabled { client.toggle() }
                client.usageSync = PeerUsageSync(peer: client, configuration: configuration, automaticallyPoll: false) { _ in
                    .refused("fixture_no_import")
                }
            }
            // #205: every usage-sync row at once, with the longest values.
            try render("connections-usage-sync", theme: theme, defaults: defaults,
                       SettingsGroup(title: "Usage from this machine") {
                           PeerUsageSyncRows(last: .init(at: Date(timeIntervalSince1970: 1_793_000_000), label: "Other Mac",
                                                         projectNames: .partlyReceived, profileNames: .noneReceived,
                                                         skippedFacts: 1_234_567))
                       })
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
            services.peerTokenReadStatus = .approvalNeeded
            try render("connections-retry-first", theme: theme, defaults: defaults,
                       ConnectionsSettingsView(services: services, peer: primary, peers: peers,
                                               initialPage: .machine(primary.connectionID), readsLocalState: false))
            let blocked = PeerRetryFixture()
            let denied = AdditionalPeerConnection(id: added.id, client: added.client,
                                                  store: CachedSecretStore(backend: blocked))
            try render("connections-retry-added", theme: theme, defaults: defaults,
                       AdditionalMachineDetail(peers: peers, connection: denied))
            XCTAssertEqual(blocked.reads, 1, "Drawing a blocked machine never retries its key")
            try render("connections-key-help", theme: theme, defaults: defaults, PeerKeyAccessHelp(machineID: added.id))
            let results: [PeerCredentialRecovery.Status] = [.approvalNeeded, .unavailable, .missing, .ready]
            let timestamp = Date(timeIntervalSince1970: 1_793_000_000)
            let receipts = results.map { PeerKeyRetryReceipt(status: $0, checkedAt: timestamp) }
            XCTAssertEqual(Set(receipts.map { $0.result.text }).count, results.count)
            try render("connections-key-results", theme: theme, defaults: defaults,
                       SettingsGroup {
                           ForEach(receipts, id: \.status.rawValue) { receipt in
                               PeerKeyRetryRow(machineID: added.id, status: receipt.status, retry: {
                                   XCTFail("Rendering cannot retry")
                                   return .missing
                               }, receipt: receipt)
                               SettingsRowDivider()
                           }
                       })
            // The Self-hosted page above has no machine; this one has a named
            // and an unnamed machine, each with a model to price.
            defaults.set(["fixture-inference.local": "Fixture inference machine with a long name"],
                         forKey: SelfHostedNameRules.defaultsKey)
            try render("self-hosted-machines", theme: theme, defaults: defaults,
                       SelfHostedNamesSettingsView(
                        detectedModels: [.init(host: "fixture-inference.local", model: "fixture-model", tokens: 1_234_567),
                                         .init(host: "100.64.0.43", model: "default", tokens: 42)],
                        defaults: defaults, loadsLedger: false))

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
                       DiagnosticsSettingsView(quotaSources: [("Claude", splitLimitReaders(now: Date())),
                                                              ("Codex", VisualizerLocalization.text("No reading yet"))],
                                               pricing: PricingHealthMonitor(defaults: defaults), sources: registry.sources))
        }
    }

    /// A menu whose longest choice is wider than the row stays on the page:
    /// natural width beside its label, at most the row's width under it. The
    /// French Overview choice was drawn past the page in Retro. Independent of
    /// the process language, so the English pass covers it too.
    func testLongMenuChoicesStayInsideTheRow() throws {
        let choices = ["Suivre le mode du tableau de bord",
                       "A deliberately long choice that no settings row can show in full at this width"]
        for theme in [VisualTheme.standard, .retro] {
            let defaults = isolatedDefaults("settings-long-menu")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            for (index, choice) in choices.enumerated() {
                for selected in [0, 1] {
                    try render("long-menu-\(index)-\(selected)", theme: theme, defaults: defaults,
                               SettingsGroup(title: "Menus") {
                                   SettingsControlRow(title: "Vue d’ensemble") { stacked in
                                       ThemedMenuPicker("Overview", selection: .constant(selected),
                                                        options: [(0, choice), (1, "Auto")],
                                                        allowsCompression: stacked)
                                   }
                               })
                }
            }
        }
    }

    /// An over-compressed label still fits inside the margins. Check where
    /// the disabled picker actually lands, including the roomy case (#215).
    func testAccentMenuMovesBelowItsFrenchLabelBeforeItWraps() throws {
        let french = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
        func text(_ key: String) -> String { VisualizerLocalization.text(key, bundle: french) }
        let title = text("Accent colour")
        for theme in [VisualTheme.standard, .retro] {
            let defaults = isolatedDefaults("appearance-menu-fit")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            for width in [SettingsLayout.pageWidth, CGFloat(560)] {
                var frames: [String: CGRect] = [:]
                try render("accent-menu-\(Int(width))", theme: theme, defaults: defaults, width: width,
                           ThemedSettingsControlRow(title: title, detail: theme.isRetro ? text("Fixed in Retro CRT") : nil) { stacked in
                               ThemedMenuPicker(title, selection: .constant(AccentChoice.app),
                                                options: AccentChoice.allCases.map { ($0, text($0.title)) },
                                                allowsCompression: stacked)
                                   .frame(minWidth: 198, alignment: .leading)
                                   .background(GeometryReader { proxy in
                                       Color.clear.preference(key: SettingsMenuFrames.self,
                                                              value: ["accent": proxy.frame(in: .named("accent-row"))])
                                   })
                           }
                           .disabled(theme.isRetro)
                           .padding(.horizontal, 14)
                           .coordinateSpace(.named("accent-row"))
                           .onPreferenceChange(SettingsMenuFrames.self) { frames = $0 })
                let frame = try XCTUnwrap(frames["accent"])
                XCTAssertLessThanOrEqual(frame.maxX, width - 13.99)
                if width == SettingsLayout.pageWidth {
                    XCTAssertEqual(frame.minX, 14, accuracy: 1)
                    XCTAssertGreaterThan(frame.minY, 20)
                } else {
                    XCTAssertGreaterThan(frame.minX, 200)
                }
            }
        }
    }

    /// The Dashboard group's two rows with their French copy: one menu that is
    /// too wide widened the group and pushed the other into the gutter too.
    /// Each menu's own frame must end inside the group's padding.
    func testBothDashboardMenusEndInsideTheGroup() throws {
        let french = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
        func text(_ key: String) -> String { VisualizerLocalization.text(key, bundle: french) }
        let rows = [("Layout", ["By provider", "Limits on top"]), ("Overview", ["Follow dashboard mode", "Always large"])]
        for theme in [VisualTheme.standard, .retro] {
            let defaults = isolatedDefaults("settings-dashboard-menus")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            for selected in [0, 1] {
                var frames: [String: CGRect] = [:]
                try render("dashboard-menus-\(selected)", theme: theme, defaults: defaults,
                           SettingsGroup(title: text("Dashboard")) {
                               ForEach(rows, id: \.0) { row in
                                   SettingsControlRow(title: text(row.0)) { stacked in
                                       ThemedMenuPicker(row.0, selection: .constant(selected),
                                                        options: row.1.enumerated().map { ($0.offset, text($0.element)) },
                                                        allowsCompression: stacked)
                                           .background(GeometryReader { proxy in
                                               Color.clear.preference(key: SettingsMenuFrames.self,
                                                                      value: [row.0: proxy.frame(in: .named("settings-group"))])
                                           })
                                   }
                               }
                           }
                           .coordinateSpace(.named("settings-group"))
                           .onPreferenceChange(SettingsMenuFrames.self) { frames = $0 })
                XCTAssertEqual(Set(frames.keys), Set(rows.map(\.0)), "both menus must report their frame")
                for (name, frame) in frames {
                    XCTAssertGreaterThan(frame.width, 40, "\(theme) \(name)")
                    XCTAssertGreaterThanOrEqual(frame.minX, 13.99, "\(theme) \(name)")
                    XCTAssertLessThanOrEqual(frame.maxX, SettingsLayout.pageWidth - 13.99, "\(theme) \(name)")
                }
            }
        }
    }

    /// The Overview choice also fits in full once it has its own line: nothing
    /// is cut in Retro, whose monospaced label is the widest.
    func testFrenchOverviewChoiceIsNotCutInRetro() throws {
        let french = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
        let size = NSFont.preferredFont(forTextStyle: .callout).pointSize
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        // The Retro menu button: 8pt padding each side, two 8pt gaps, a 7pt chevron.
        let available = SettingsLayout.pageWidth - 2 * 14 - (2 * 8 + 2 * 8 + 7)
        for key in ["Follow dashboard mode", "Always large", "By provider", "Limits on top"] {
            let label = VisualizerLocalization.text(key, bundle: french)
            XCTAssertLessThanOrEqual((label as NSString).size(withAttributes: [.font: font]).width, available, label)
        }
    }

    /// Section names and menu choices come from Core models as English copy;
    /// each one Settings shows needs an entry in both tables.
    func testMenuChoicesAndSectionNamesHaveBothLanguages() throws {
        let copy = DashboardSection.allCases.map(\.title) + ActivitySourceVisibilityMode.allCases.map(\.displayName)
            + PricingHealthMonitor.CatalogSource.allCases.map(\.title) + ["30 days", "90 days", "1 year"]
            + ["%@ visibility", "%@, %@ of %@, %@", "Move %@ up", "Move %@ down"]
        for code in ["en", "fr"] {
            let table = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)))
            for key in copy {
                XCTAssertNotEqual(table.localizedString(forKey: key, value: "missing", table: nil), "missing", "\(code): \(key)")
            }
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

private struct SettingsMenuFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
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
    var peerTokenNote: String? { nil }
    var peerTokenReadStatus: PeerCredentialRecovery.Status = .ready
    func savePeerToken(_ text: String) -> Bool { false }
    func removePeerToken() -> Bool { false }
    private(set) var peerRetryCount = 0
    func retrySavedPeerToken() -> PeerCredentialRecovery.Status {
        peerRetryCount += 1
        return peerTokenReadStatus
    }
}
