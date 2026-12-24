import Darwin
import Foundation
import ClaudeVisualizerCore

// agent-cli lane — the app's side of the control channel.
//
// The app target is not linked into this runner, so the router is checked two
// ways: its pure rules (`AppControlRules.swift`, in Core) run here for real
// against fixtures and private temp folders, and the app files that bind those
// rules to the app's objects are pinned by source — every routed command has a
// case, every setting has an owner, the Other Mac switch is never a blind
// toggle, nothing new touches the Keychain or logs a secret, and the app starts
// and stops one control server.

func runAgentCLIAppTests() {
    testAppRouterHandlesEveryRoutedCommand()
    testAppSettingsBindEverySetting()
    testAppDestructiveCommandsNeedConfirmation()
    testAppNewFilesStayOffTheKeychainAndNeverLogSecrets()
    testAppStartsAndStopsOneControlServer()
    testAppInstallLinksBothCommandNames()
    testAppQueryMappingAndAnswers()
    testAppSessionsAndLiveRowsAreProjectedPrivately()
    testAppListenerWordsAndKeyGuides()
    testAppDoctorChecks()
    testAppMoneyAndArguments()
    testAppBackupsListAndStagingFolders()
    testAppCLIChangesReachOpenSettingsPages()
    testAppStorageTasksShareOneGate()
    testAppRestoreByIDKeepsTheNewestOnlyRule()
    testAppSessionsSayWhyAnExportCannotBeListed()
    testAppSessionsCountBeyondTheExportCaps()
    testAppProvidersRefreshRefusesUnknownNames()
    testAppKeyRevokeIsSafeToRepeat()
    testAppHistoryNeverTrapsOnArchiveValues()
    testCurrentWeekSnapshotKeepsUnknownCostAvailability()
    testAppKeyHintsSendSecretsToAPrivateFile()
    testSettingsStorageMeasuresAgainWhenATaskFinishes()
    testAppOtherMacSessionsAreCountedInFull()
    testAppLegacyImportsOnlyAtLaunchAndNeverTheOutboundKey()
    testAppStatusCarriesTheOverview()
    testAppUnusableKeyListAndRefusedKeychainSayWhatToDo()
    testAppParityCommandsCallTheSettingsOwners()
    print("Agent CLI app checks passed")
}

/// F6-1/F6-2 (wave 6): the app side of the legacy import. The store now
/// imports a token of any shape (a 1.3.26 Mac's shared token may be a vz-
/// key), so what keeps this Mac's OWN outbound key out is the app: the peer
/// import runs only from the launch-time read, and saving a key from the
/// other Mac closes the import BEFORE the Keychain item is written. The
/// second marker is the app's defaults.
private func testAppLegacyImportsOnlyAtLaunchAndNeverTheOutboundKey() {
    let services = acaSource(acaServices + "ExternalServices.swift")
    acaExpect(services.contains("AccessKeyStore(directory: VisualizerPaths.liveDirectory,\n"
                                + "                                  legacyMarkers: UserDefaultsAccessKeyLegacyMarkers(defaults: defaults))"),
              "the app's key list keeps its second legacy marker in the app's defaults")
    acaExpect(acaCount("refreshPeerToken(migrateLegacy: true)", in: services) == 1
              && acaSection(services, from: "init(defaults: UserDefaults = .standard) {", to: "accessKeysObserver = accessKeys.addObserver")
                .contains("refreshPeerToken(migrateLegacy: true)"),
              "the Other Mac token is imported only from the launch-time read in init")
    acaExpect(acaCount("accessKeys.migrateLegacy(.peer", in: services) == 1
              && acaCount("migrateLegacyDashboardToken()", in: services) == 2
              && acaCount("func migrateLegacyDashboardToken()", in: services) == 1
              && acaSection(services, from: "private func startDashboard()", to: "let server = dashboardServer")
                .contains("migrateLegacyDashboardToken()"),
              "each kind has one migration call: peer at launch, the dashboard where it starts")
    let save = acaSection(services, from: "func savePeerToken(_ text: String) -> Bool {", to: "func removePeerToken()")
    let close = save.range(of: "accessKeys.markLegacyChecked(.peer)")
    let write = save.range(of: "try peerCredentials.save(value)")
    acaExpect(close != nil && write != nil && close!.lowerBound < write!.lowerBound,
              "saving a key from the other Mac closes the import before it writes the Keychain item")
    acaExpect(save.contains("guard accessKeys.markLegacyChecked(.peer) || accessKeys.isLegacyImported(.peer) else {"),
              "every save sets the markers (the second one too), whether or not the file had one")
    acaExpect(!save.contains("refreshPeerToken(migrateLegacy") && !save.contains("importLegacy"),
              "and never imports what it saves")
}

/// F6-4 (wave 6): `visualizer status` also answers the app's Overview: the
/// Alerts panel (from the SAME `dashboardAlerts(for:)` builder the panel and
/// the compact risk chip use) and the Recent events feed (the scanner's
/// `recentSessionEvents`), privacy-safe, always present, never made up.
private func testAppStatusCarriesTheOverview() {
    // The router reads the dashboard's own builders.
    let router = acaSource(acaServices + "AppControlRouter.swift")
    let status = acaSection(router, from: "private func status()", to: "private func statusUsage()")
    acaExpect(status.contains("alerts: overviewAlerts(), recentEvents: AppControlOverview.recentEvents(scanner.recentSessionEvents))"),
              "status lists the scanner's recent events")
    acaExpect(status.contains("dashboardAlerts(for: scanner).map { alert in")
              && status.contains("AppControlOverview.alert(critical: alert.isCritical, sessionName: alert.sessionName,")
              && status.contains("provider: alert.provider, accountLevel: alert.accountLevel,")
              && acaCount("dashboardAlerts(for:", in: router) == 1,
              "and the alerts of the one builder the dashboard uses")
    let alerts = acaSource(acaViews + "DashboardAlerts.swift")
    acaExpect(acaCount("provider: session.provider.rawValue", in: alerts) == 6
              && alerts.contains("provider: provider.lowercased(),\n                accountLevel: true")
              && alerts.contains("var isCritical: Bool { color == .red }"),
              "every session alert names its provider; a limit row is account-level; red is critical")

    // The projection: severity, project label, provider, message.
    let critical = AppControlOverview.alert(critical: true, sessionName: "visualizer", provider: "claude",
                                            accountLevel: false, message: "Context 92% full (250K)")
    acaExpect(critical == OverviewAlert(severity: "critical", project: "visualizer", provider: "claude",
                                        message: "Context 92% full (250K)"), "a red session alert is critical: \(critical)")
    let limit = AppControlOverview.alert(critical: false, sessionName: "Codex", provider: "codex", accountLevel: true,
                                         message: "5-hour limit at 85%")
    acaExpect(limit == OverviewAlert(severity: "warning", project: nil, provider: "codex", message: "5-hour limit at 85%")
              && limit.json["project"] is NSNull, "an account-level limit has no project (null) and is a warning")
    let privateName = AppControlOverview.alert(critical: true, sessionName: "~/client-work", provider: "codex",
                                               accountLevel: false, message: "Blocked a write to ~/notes")
    acaExpect(privateName.project == "Codex session" && privateName.message == AppControlOverview.hiddenMessage,
              "a project or hook message that could name a private file is never passed on: \(privateName)")

    // Events: newest first, at most 20, the dashboard's kinds and words.
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    var feed: [RecentSessionEvent] = [
        RecentSessionEvent(sessionId: "a", provider: "claude", timestamp: t0, sessionName: "visualizer",
                           message: "available", icon: "checkmark.circle.fill", color: "green"),
        RecentSessionEvent(sessionId: "b", provider: "codex", timestamp: t0.addingTimeInterval(60), sessionName: "website",
                           message: "goal accomplished", icon: "checkmark.seal.fill", color: "gold"),
        RecentSessionEvent(sessionId: "c", provider: "hermes", timestamp: t0.addingTimeInterval(30), sessionName: "~/private-repo",
                           message: "tasks completed (5)", icon: "checkmark.seal.fill", color: "gold"),
    ]
    let events = AppControlOverview.recentEvents(feed)
    acaExpect(events.map(\.project) == ["website", "Hermes session", "visualizer"]
              && events.map(\.kind) == ["accomplished", "accomplished", "finished"]
              && events.map(\.provider) == ["codex", "hermes", "claude"]
              && events.map(\.message) == ["goal accomplished", "tasks completed (5)", "finished and ready"]
              && events.first?.time == t0.addingTimeInterval(60),
              "events are newest first, with their kind, a privacy-safe project and the panel's words: \(events)")
    for index in 0..<30 {
        feed.append(RecentSessionEvent(sessionId: "n\(index)", provider: "claude", timestamp: t0.addingTimeInterval(Double(100 + index)),
                                       sessionName: "fan-\(index)", message: "available", icon: "checkmark.circle.fill", color: "green"))
    }
    let capped = AppControlOverview.recentEvents(feed)
    acaExpect(capped.count == AppControlOverview.maximumEvents && AppControlOverview.maximumEvents == 20
              && capped.first?.project == "fan-29", "at most 20, the newest kept")
    acaExpect(AppControlOverview.recentEvents([]).isEmpty, "nothing finished: an empty list, never a made-up row")

    // The result: always present, round-trips, and renders the two sections.
    let base = StatusResult(app: AppInfo(version: "1", build: "1"), sessions: SessionCounts(working: 0, available: 0, total: 0),
                            sessionsUnavailableReason: nil, limits: [], balances: [], listeners: [],
                            keys: KeyCounts(dashboard: 0, peer: 0, requireKeyOnThisMac: false),
                            usage: StatusUsage(today: nil, last7Days: nil, unavailableReason: nil))
    acaExpect((base.json["alerts"] as? [Any])?.isEmpty == true && (base.json["recentEvents"] as? [Any])?.isEmpty == true,
              "with nothing to say, alerts and recentEvents are present and empty")
    var mutated = base.json
    mutated.removeValue(forKey: "alerts")
    acaExpect(StatusResult(json: mutated) == nil, "an answer without alerts does not decode: the field is always there")
    var full = base
    full.alerts = [critical, limit]
    full.recentEvents = Array(events.prefix(1))
    acaExpect(StatusResult(json: full.json) == full, "alerts and events round-trip")
    let style = VisualizerCLIRender.Style(now: t0, timeZone: TimeZone(identifier: "UTC")!)
    let empty = VisualizerCLIRender.human(commandID: "status", result: base.json, style: style) ?? ""
    acaExpect(empty.contains("\nAlerts:      none\n") && empty.hasSuffix("\nRecent events: none"),
              "the human view says none for both:\n\(empty)")
    let text = VisualizerCLIRender.human(commandID: "status", result: full.json, style: style) ?? ""
    acaExpect(text.contains("\nAlerts:\n  critical  visualizer (Claude): Context 92% full (250K)\n  warning   Codex: 5-hour limit at 85%\n")
              && text.hasSuffix("\nRecent events:\n  2026-09-21 14:14  website (Codex): goal accomplished"),
              "and lists them in the panel's words:\n\(text)")
}

// MARK: - Helpers

private func acaExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: [agent-cli app] \(message)\n", stderr)
        exit(1)
    }
}

private let acaRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let acaServices = "visualizer/visualizer/ClaudeVisualizer/Services/"
private let acaAppFiles = ["AppControlRouter.swift", "AppControlSettings.swift", "AppControlAccounts.swift",
                           "AppControlParity.swift", "AppControlStorage.swift", "StorageWorkGate.swift", "SettingsChangeNotice.swift"]
private let acaViews = "visualizer/visualizer/ClaudeVisualizer/Views/"

private func acaSource(_ relative: String) -> String {
    (try? sourceText(contentsOf: acaRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

/// The text between two markers (the first after `start`).
private func acaSection(_ text: String, from start: String, to end: String) -> String {
    guard let lower = text.range(of: start) else { return "" }
    let rest = text[lower.upperBound...]
    guard let upper = rest.range(of: end) else { return String(rest) }
    return String(rest[..<upper.lowerBound])
}

private func acaCount(_ needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}

private func acaWithTempRoot(_ body: (URL) -> Void) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("visualizer-agentcli-app-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    body(root)
}

private func acaJSON(_ text: String) -> Data { Data(text.utf8) }

// MARK: - Source pins

/// #192 parity: every Settings action that had no command now calls the object
/// the Settings window calls, and nothing but the key setters reads a secret.
private func testAppParityCommandsCallTheSettingsOwners() {
    let parity = acaSource(acaServices + "AppControlParity.swift")
    let router = acaSource(acaServices + "AppControlRouter.swift")
    let accounts = acaSource(acaServices + "AppControlAccounts.swift")
    let settings = acaSource(acaServices + "AppControlSettings.swift")
    acaExpect(!parity.isEmpty, "the parity bindings source exists")
    for id in ["peer.machines.list", "peer.machines.add", "peer.machines.remove", "peer.machines.set", "peer.key.retry",
               "display.reset", "names.models.list", "names.models.set", "names.models.remove", "dashboard.open"] {
        acaExpect(router.contains("case \"\(id)\":"), "the app router handles \(id)")
    }
    // #200: Open in browser is the button's own call, refused (never opened)
    // while the dashboard does not answer, and it never grants access.
    let open = acaSection(parity, from: "func openDashboard()", to: "// MARK: - Self-hosted model names and prices")
    acaExpect(open.contains("DashboardOpenRules.refusal(enabled: services.dashboardEnabled,")
              && open.contains("reachable: services.dashboardReachable)")
              && open.contains("guard services.openDashboardInBrowser() else { return .failure(DashboardOpenRules.browserFailure) }")
              && open.contains("url: services.dashboardOpenURL.absoluteString"),
              "dashboard open calls what Settings › Open in browser calls, only while the dashboard answers")
    acaExpect(acaSource(acaViews + "ConnectionsSettingsView.swift").contains("{ services.openDashboardInBrowser() }"),
              "the Settings button calls the same owner")
    acaExpect(router.contains("case \"dashboard.open\": return openDashboard()"), "the router sends dashboard open to it")
    acaExpect(VisualizerCommands.all.first { $0.id == "dashboard.open" }.map { !$0.destructive && !$0.sharesSecret } == true
              && AppControlGate.confirmationFailure(command: "dashboard.open", args: [:]) == nil,
              "dashboard open needs no --yes: the page is this Mac's own loopback page")
    acaExpect(router.contains("peers: PeerConnections") && router.contains("self.peers = peers"),
              "the control host holds the machines the Settings page edits")
    acaExpect(acaSource("visualizer/visualizer/ClaudeVisualizer/App.swift")
                .contains("AppControlHost(scanner: scanner, services: services, peer: peer, peers: peers)"),
              "the app gives it the same PeerConnections the window uses")
    // The window's own owners, by name.
    for owner in ["peers.addMachine()", "peers.removeMachine(id: id)", "connection.saveToken(secret)", "connection.removeToken()",
                  "connection.retrySavedToken()", "services.retrySavedPeerToken()", "client.setLocalName(newName)",
                  "prefs.resetToDefaults()", "SelfHostedModelSettings.set(", "SelfHostedModelSettings.remove(",
                  // #222: the window's Save, which refuses a machine already listed.
                  "peers.saveAddresses(connectionID: connection.id, lan: lan, tailscale: tailscale)"] {
        acaExpect(parity.contains(owner), "the parity bindings call \(owner)")
    }
    // Never a blind toggle: asking twice cannot flip it back.
    acaExpect(parity.contains("if let wantOn, client.enabled != wantOn {\n            client.toggle()"),
              "peer machines set --view reads the state first")
    acaExpect(parity.contains("let changed = !prefs.isDefault\n        if changed { prefs.resetToDefaults() }"),
              "display reset does what the button does, and only while something differs")
    acaExpect(parity.contains("prefs.sectionOrder = .standard\n                for section in DashboardSection.allCases { prefs.setVisibility(.auto, for: section) }"),
              "display reset --sections does what the Sections group's Reset to default does")
    // The first machine's commands keep their own owners; --machine only adds a branch.
    for (function, branch) in [("func setPeerAddress(", "setAdditionalAddress(connection, args)"),
                               ("func setPeerKey(", "setAdditionalKey(connection, args)"),
                               ("func removePeerKey(", "removeAdditionalKey(connection)")] {
        let body = acaSection(accounts, from: function, to: "\n    }\n")
        acaExpect(body.contains("machineTarget(args)") && body.contains(branch), "\(function) routes --machine to the added machine")
    }
    acaExpect(accounts.contains("services.savePeerToken(secret)") && accounts.contains("services.removePeerToken()"),
              "the first machine's key still goes to its own owner")
    // The one new secret reader hands the key straight to its Keychain owner.
    acaExpect(acaCount("AppControlArgs.string(args, \"secret\")", in: parity) == 1, "only peer key set --machine reads a secret here")
    let additionalKey = acaSection(parity, from: "func setAdditionalKey(", to: "func removeAdditionalKey(")
    acaExpect(additionalKey.contains("connection.saveToken(secret)") && !additionalKey.contains("\\(secret"),
              "an added machine's key goes to its Keychain owner and into no message")
    // Settings: the first machine's name and the tool folders.
    acaExpect(settings.contains("case \"network.other-mac.name\": peer.setLocalName(text)"), "the first machine's name goes to its owner")
    acaExpect(settings.contains("SourceFolderSettings.set(kind, path: text"), "tool folders go through the picker's own key")
    // #200: a tool folder's `changed` is the owner's own result, decided
    // before the generic label-versus-value comparison could run.
    let setBody = acaSection(settings, from: "func setSetting(", to: "func resetSettings(")
    let folderLine = setBody.range(of: "if let folder = Self.sourceFolderChange(spec, value, home: FileManager.default.homeDirectoryForCurrentUser,")
    let genericLine = setBody.range(of: "let changed = settingValue(id) != value")
    acaExpect(folderLine != nil && genericLine != nil && folderLine!.lowerBound < genericLine!.lowerBound
              && setBody.contains("return folder\n"),
              "settings set answers a tool folder with the owner's change result, before the generic comparison")
    let folderChange = acaSection(settings, from: "static func sourceFolderChange(", to: "/// Changes only the requested visibility switch")
    acaExpect(folderChange.contains("SourceFolderSettings.change(settingID: spec.id, value: text, home: home, defaults: defaults)")
              && folderChange.contains("changed: change.changed, warnings: change.warnings")
              && !folderChange.contains("settingValue("),
              "the folder answer keeps SourceFolderSettings.set's Boolean, never a label comparison")
    acaExpect(acaSection(settings, from: "func sourceFolderValue(", to: "/// The folder picker's own key")
                .contains("SourceFolderSettings.value(kind, home:"), "settings list shows a tool folder's label, never its full path")
    // Self-hosted models: one owner for the page and the command.
    let models = acaSource(acaViews + "SelfHostedNamesSettingsView.swift")
    acaExpect(models.contains("SelfHostedModels.save(config, host: detected.host, detectedModel: detected.model, defaults: defaults)")
              && acaSource("Sources/ClaudeVisualizerCore/SettingsParity.swift").contains("SelfHostedModels.save(configuration, host: host, detectedModel: model"),
              "the page and the command save a model through SelfHostedModels.save")
}

private func testAppRouterHandlesEveryRoutedCommand() {
    let router = acaSource(acaServices + "AppControlRouter.swift")
    acaExpect(!router.isEmpty, "the app router source exists")
    let dispatch = acaSection(router, from: "switch command {", to: "default: return .failure(AppControlGate.unknownCommand(command))")
    acaExpect(!dispatch.isEmpty, "the router dispatches on the command id and refuses unknown ones")
    for id in VisualizerCommands.routedIDs {
        // A label may share one `case` with its siblings (`case "cli.status", "cli.install", ...:`).
        let labelled = dispatch.components(separatedBy: "\n").contains { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("case ")
                && (line.contains("\"\(id)\":") || line.contains("\"\(id)\","))
        }
        acaExpect(labelled, "the app router handles \(id)")
        acaExpect(VisualizerCLIResults.appResultType(for: id) != nil, "\(id) has a typed result")
    }
    for id in VisualizerCommands.clientOnlyIDs {
        acaExpect(!dispatch.contains("case \"\(id)\":"), "\(id) never reaches the app")
    }
    acaExpect(router.contains("nonisolated final class AppControlRouter: ControlRouter")
              && router.contains("await host.handle(command: command"),
              "the router is called off the main thread and hops to the main-actor host")
    acaExpect(router.contains("@MainActor\nfinal class AppControlHost"), "the host lives on the main actor")
    acaExpect(router.contains("ExternalStateExporter.didPublish"), "sessions, limits and balances read the published export")
    acaExpect(router.contains("liveLedgerPath: UsageReportCoordinator.liveLedgerPath")
              && acaSource("Sources/ClaudeVisualizerCore/ReadOnlyQueryService.swift").contains("UsageLedgerStore.openReadOnly(path: liveLedgerPath)")
              && !router.contains("UsageLedgerStore(path:"),
              "the router's query service opens the ledger read-only")
    acaExpect(router.contains("UsageReportArchive(root: UsageReportExportService.liveArchiveRoot)")
              && router.contains("caller: .loopback()"),
              "reports come from the app's own archive, asked as this Mac")
    acaExpect(router.contains("scanner.pricingHealth.snapshot"),
              "pricing reads the price-list checks directly")
    acaExpect(router.contains("AppControlSessions.peerSessionsForCLI(state.sessions")
              && !router.contains("AppControlSessions.peerRows(peer.visibleSessions")
              && router.contains("peer.freshness != .live"),
              "the other Mac's sessions come from its live snapshot, not the pane's capped display list")
}

private func testAppSettingsBindEverySetting() {
    let settings = acaSource(acaServices + "AppControlSettings.swift")
    acaExpect(!settings.contains("showHermesSleepers") && !settings.contains("display.show-idle-hermes"),
              "retired idle Hermes defaults have no settings reader or writer")
    acaExpect(!settings.isEmpty, "the settings bindings source exists")
    let reading = acaSection(settings, from: "func settingValue(_ id: String)", to: "func applySetting(")
    let writing = acaSection(settings, from: "func applySetting(", to: "// MARK: - Commands")
    let sections = acaSection(settings, from: "static func section(for id: String)", to: "static func notificationField(")
    let notifications = acaSection(settings, from: "static func notificationField(", to: "static func listenerName(")
    for spec in SettingsCatalog.all {
        let quoted = "\"\(spec.id)\""
        if spec.id.hasPrefix("display.section-") && spec.id != "display.section-order" {
            acaExpect(sections.contains(quoted), "\(spec.id) maps to its dashboard section")
            acaExpect(DashboardSection(rawValue: String(spec.id.dropFirst("display.section-".count))) != nil,
                      "\(spec.id) names a real section by its raw value")
        } else if spec.id.hasPrefix("notifications.") {
            acaExpect(notifications.contains("case \(quoted):"), "\(spec.id) maps to its notification toggle")
        } else {
            acaExpect(reading.contains("case \(quoted):"), "\(spec.id) has a reader")
            acaExpect(writing.contains("case \(quoted):"), "\(spec.id) has a writer")
        }
    }
    acaExpect(reading.contains("if let section = Self.section(for: id)")
              && reading.contains("if let field = Self.notificationField(for: id)")
              && writing.contains("prefs.setVisibility(mode, for: section)")
              && writing.contains("manager.settings = settings") && writing.contains("settings.save()"),
              "sections go through DisplayPreferences, notifications through NotificationManager + save()")

    // The owners INVENTORY-SETTINGS names, never a file behind them.
    for owner in ["prefs.sectionOrder = DashboardSectionOrder(",
                  "services.setDashboardEnabled(on)", "services.setDashboardLAN(on)", "services.setDashboardTailscale(on)",
                  "peer.setLANAddress(text)", "peer.setAddress(text)", "services.setPeerLAN(on)", "services.setPeerTailscale(on)",
                  "services.setBlobWorldEnabled(on)", "services.setPeerBlobsEnabled(on)",
                  "services.setRequireKeyOnThisMac(on)", "pricing.checkUnpriced = on", "pricing.catalogSource = source",
                  "pricing.notify = on", "VisualTheme.defaultsKey", "MenuBarIconStyle.defaultsKey",
                  "DashboardLayout.defaultsKey", "\"dashboardCompactMode\"",
                  "BlobWorldRuntimePolicy.awakeOnlyDefaultsKey", "BlobWorldRuntimePolicy.hideNamesDefaultsKey"] {
        acaExpect(settings.contains(owner), "settings go through their owner: \(owner)")
    }
    acaExpect(!settings.contains("display-settings.json") && !settings.contains("notification-settings.json")
              && !settings.contains("SecureAtomicFileWriter"),
              "no setting is written behind its owner's back")

    // network.other-mac: one switch, both halves, never a blind toggle.
    let otherMac = acaSection(writing, from: "case \"network.other-mac\":", to: "case \"network.other-mac.lan-address\":")
    acaExpect(otherMac.contains("if peer.enabled != on { peer.toggle() }") && otherMac.contains("services.setPeerServing(on)"),
              "Other Mac turns the client and the server on or off together, idempotently")
    for file in acaAppFiles {
        let text = acaSource(acaServices + file)
        acaExpect(acaCount("peer.toggle()", in: text) == acaCount("if peer.enabled != on { peer.toggle() }", in: text),
                  "\(file) never toggles Other Mac without checking its state first")
        acaExpect(!text.contains("services.toggleDashboard()") && !text.contains("services.toggleBlobWorld()")
                  && !text.contains("services.togglePeerBlobs()"),
                  "\(file) uses the idempotent setters, never a toggle")
    }

    // Generic set is safe to repeat: read first, call the owner only on a change.
    let set = acaSection(settings, from: "func setSetting(", to: "func resetSettings(")
    let changedLine = set.range(of: "let changed = settingValue(id) != value")
    let applyLine = set.range(of: "applySetting(id, value")
    acaExpect(changedLine != nil && applyLine != nil && changedLine!.lowerBound < applyLine!.lowerBound
              && set.contains("if changed {"),
              "settings set compares with the current value before calling the owner")
    acaExpect(set.contains("AppControlArgs.flag(args, \"accept-disclosure\")"),
              "the disclosure is accepted only with --accept-disclosure")
    acaExpect(writing.contains("GLMQuotaDisclosure.activation") && writing.contains("KimiQuotaDisclosure.activation")
              && settings.contains("\"disclosure_required\"") && settings.contains("detail: [\"disclosure\": disclosure]"),
              "GLM and Kimi refuse with their own disclosure text until it is accepted")
    let reset = acaSection(settings, from: "func resetSettings(", to: "func networkStatus(")
    acaExpect(reset.contains("where settingValue(spec.id) != spec.defaultValue")
              && reset.contains("applySetting(spec.id, spec.defaultValue, acceptDisclosure: false)"),
              "reset changes only what differs, through the same owners")
}

private func testAppDestructiveCommandsNeedConfirmation() {
    let destructive = Set(VisualizerCommands.all.filter(\.destructive).map(\.id))
    acaExpect(destructive.isSuperset(of: ["access-log.clear", "peer.key.remove", "keys.revoke", "providers.key.remove",
                                          "backups.restore", "history.clear"]),
              "the table marks the commands that delete or replace data")
    for id in VisualizerCommands.routedIDs {
        let refusal = AppControlGate.confirmationFailure(command: id, args: [:])
        if destructive.contains(id) {
            acaExpect(refusal?.code == ControlClientError.confirmationRequired && refusal?.exit == .refused,
                      "\(id) refuses without confirmed: true")
            acaExpect(AppControlGate.confirmationFailure(command: id, args: ["confirmed": true]) == nil,
                      "\(id) runs once confirmed")
            acaExpect(AppControlGate.confirmationFailure(command: id, args: ["confirmed": "true"]) != nil
                      && AppControlGate.confirmationFailure(command: id, args: ["confirmed": 1]) != nil,
                      "\(id) takes only a real JSON true")
        } else if AppControlGate.sharesSecretOrGrantsAccess(command: id, args: [:]) {
            // #192: sharing a secret or granting access needs --yes too.
            acaExpect(refusal?.code == ControlClientError.confirmationRequired
                      && refusal?.message.contains(AppControlGate.sharesSecretSentence) == true,
                      "\(id) shares a secret or grants access: it needs --yes")
            acaExpect(AppControlGate.confirmationFailure(command: id, args: ["confirmed": true]) == nil,
                      "\(id) runs once confirmed")
        } else {
            acaExpect(refusal == nil, "\(id) needs no confirmation")
        }
    }
    acaExpect(AppControlGate.confirmationFailure(command: "settings.reset", args: ["page": "network"]) != nil
              && AppControlGate.confirmationFailure(command: "settings.reset", args: ["page": "network", "confirmed": true]) == nil
              && AppControlGate.confirmationFailure(command: "settings.reset", args: ["id": "display.theme"]) == nil,
              "settings reset --page is destructive; one setting is not")

    let router = acaSource(acaServices + "AppControlRouter.swift")
    let handle = acaSection(router, from: "func handle(command: String, arguments: AppControlArguments, operation: ControlOperation)", to: "switch command {")
    acaExpect(handle.contains("AppControlGate.confirmationFailure(command: command, args: args)"),
              "the app checks confirmation before dispatching any command, whoever sent it")
}

private func testAppNewFilesStayOffTheKeychainAndNeverLogSecrets() {
    let files = acaAppFiles.map { acaServices + $0 } + ["Sources/ClaudeVisualizerCore/AppControlRules.swift"]
    for file in files {
        let text = acaSource(file)
        acaExpect(!text.isEmpty, "\(file) exists")
        for forbidden in ["SecItem", "kSecReturnData", "kSecAttrAccount", "kSecClass", "/usr/bin/security"] {
            acaExpect(!text.contains(forbidden), "\(file) never touches the Keychain directly (\(forbidden))")
        }
        for logger in ["NSLog(", "print(", "debugPrint(", "dump(", "os_log(", "Logger("] {
            acaExpect(!text.contains(logger), "\(file) logs nothing, so no secret can reach a log (\(logger))")
        }
    }
    // The new public files need no privacy-scan allowlist entry.
    for file in files + ["Tests/RegressionTests/AgentCLIAppTests.swift"] {
        let lowered = acaSource(file).lowercased()
        for fragment in ReadOnlyPrivacyRules.forbiddenValueFragments + ["tic" + "-tools"] {
            acaExpect(!lowered.contains(fragment.lowercased()), "\(file) carries no private fragment (\(fragment))")
        }
    }
    // A secret is read in exactly the two setters and handed to its owner.
    let accounts = acaSource(acaServices + "AppControlAccounts.swift")
    acaExpect(acaCount("AppControlArgs.string(args, \"secret\")", in: accounts) == 2,
              "only peer key set and providers key set read the secret")
    let peerKey = acaSection(accounts, from: "func setPeerKey(", to: "func removePeerKey(")
    acaExpect(peerKey.contains("services.savePeerToken(secret)") && !peerKey.contains("\\(secret"),
              "the key from the other Mac goes to its Keychain owner and into no message")
    let providerKey = acaSection(accounts, from: "func setProviderKey(", to: "func removeProviderKey(")
    acaExpect(providerKey.contains("save(apiKey: secret)") && providerKey.contains("save(managementKey: secret)")
              && !providerKey.contains("\\(secret"),
              "provider keys go to their coordinators and into no message")
    for file in acaAppFiles {
        let text = acaSource(acaServices + file)
        acaExpect(!text.contains("args[\"secret\"]") && !text.contains("\"secret\":"),
                  "\(file) never puts a secret into an answer")
    }
    // The ONE answer that carries a secret is the key just created.
    acaExpect(acaCount("secret: created.secret", in: accounts) == 1, "keys create returns its secret once")

    let app = acaSource("visualizer/visualizer/ClaudeVisualizer/App.swift")
    for line in app.split(separator: "\n") where line.contains("NSLog(") {
        acaExpect(line.contains("Visualizer data migration unavailable") || line.contains("Visualizer control channel unavailable"),
                  "App.swift logs only the migration and control-channel failures: \(line)")
    }
}

private func testAppStartsAndStopsOneControlServer() {
    let app = acaSource("visualizer/visualizer/ClaudeVisualizer/App.swift")
    let objects = acaSection(app, from: "private enum AppObjects {", to: "@main")
    acaExpect(acaCount("ControlServer(", in: app) == 1 && objects.contains("ControlServer("),
              "App.swift creates one control server, in AppObjects")
    acaExpect(objects.contains("static let controlServer: ControlServer? = {")
              && objects.contains("static let controlHost = AppControlHost(scanner: scanner, services: services, peer: peer, peers: peers)"),
              "the server and its host are created once per process, from the same objects the windows use")
    acaExpect(objects.contains("socketURL: ControlChannel.socketURL(flag: nil, environment: ProcessInfo.processInfo.environment)")
              && objects.contains("router: AppControlRouter(host: controlHost)"),
              "it serves the default socket (or the isolated one the environment names)")
    acaExpect(acaCount("try server.start()", in: objects) == 1
              && objects.contains("catch let error as ControlSocketError")
              && objects.contains("return nil"),
              "a second running copy (alreadyRunning) logs and keeps running without a control channel")
    acaExpect(objects.contains("NSApplication.willTerminateNotification") && objects.contains("server.stop()")
              && acaCount("server.stop()", in: app) == 1,
              "the server stops once, when the app quits")
    acaExpect(objects.contains("AppControlStaging.removeStaleExportFolders(in: VisualizerCLILocal.userTemporaryDirectory())"),
              "export folders the CLI never collected are deleted at launch")
    let initBody = acaSection(app, from: "init() {", to: "\n    }\n")
    acaExpect(acaCount("_ = AppObjects.controlServer", in: app) == 1 && initBody.contains("_ = AppObjects.controlServer"),
              "the app starts the channel once, at launch")
    // No other app file starts a control server or a second socket.
    let appRoot = acaRoot.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer")
    let files = (FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" && $0.lastPathComponent != "App.swift" }
    acaExpect(files.count > 20, "the app sources were found")
    for file in files {
        let text = (try? sourceText(contentsOf: file, encoding: .utf8)) ?? ""
        acaExpect(!text.contains("ControlServer("), "\(file.lastPathComponent) never starts a control server")
    }
    // The quit command answers before it quits.
    let router = acaSource(acaServices + "AppControlRouter.swift")
    let quit = acaSection(router, from: "private func quit()", to: "private func doctor()")
    acaExpect(quit.contains("DispatchQueue.main.asyncAfter(deadline: .now() + 0.3)")
              && quit.contains("NSApplication.shared.terminate(nil)") && quit.contains("return .ok(QuitResult(quitting: true).json)"),
              "app.quit replies first and terminates about 0.3 seconds later")
}

private func testAppInstallLinksBothCommandNames() {
    // #192: the app links `visualizer` by itself at launch; Settings shows
    // Remove and Reinstall. The rules are CommandLineToolLink's (Core,
    // covered on Linux by AgentCLICoreTests.CommandLineToolLinkTests).
    let coordinator = acaSource(acaServices + "CommandLineToolCoordinator.swift")
    let services = acaSource(acaServices + "ExternalServices.swift")
    let page = acaSource("visualizer/visualizer/ClaudeVisualizer/Views/CommandLineToolSettingsView.swift")
    acaExpect(!coordinator.isEmpty && !page.isEmpty, "the coordinator and its Settings page exist")
    acaExpect(services.contains("commandLineTool.linkAtLaunch()") && services.contains("RetiredSettings.clean(defaults)"),
              "launch links the tool and cleans the retired agent-API settings")
    let launch = acaSection(coordinator, from: "func linkAtLaunch()", to: "func refresh()")
    acaExpect(launch.contains("Task.detached") && launch.contains("ensureAtLaunch(removedByUser: removed)")
              && !launch.contains("try "),
              "the launch link runs off the main thread, respects a removal and can never stop the launch")
    acaExpect(coordinator.contains("reply(to: \"cli.install\")") && coordinator.contains("reply(to: \"cli.remove\")"),
              "Reinstall and Remove are exactly visualizer cli install / remove")
    acaExpect(page.contains("coordinator.reinstall()") && page.contains("coordinator.remove()")
              && page.contains("CommandLineToolLink.displayPath"),
              "the page shows the path with Reinstall and Remove")
    acaExpect(!coordinator.contains("createSymbolicLink") && !coordinator.contains("removeItem"),
              "the app never links or removes on its own: only CommandLineToolLink does")
    acaExpect(!coordinator.contains("8079") && !services.contains("readOnlyAPI"), "no agent-API leftovers")
}

// MARK: - Wave 3 fixes

/// A2: a change from the CLI shows in an open Settings page and is never
/// written back by that page's older copy.
private func testAppCLIChangesReachOpenSettingsPages() {
    let notice = acaSource(acaServices + "SettingsChangeNotice.swift")
    acaExpect(notice.contains("static let notificationSettings = Notification.Name(")
              && notice.contains("static let selfHostedNames = Notification.Name("),
              "one notice per Settings page that keeps an editable copy")
    let settings = acaSource(acaServices + "AppControlSettings.swift")
    let writing = acaSection(settings, from: "func applySetting(", to: "// MARK: - Commands")
    let notificationWriter = acaSection(writing, from: "if let field = Self.notificationField(for: id) {", to: "switch id {")
    let save = notificationWriter.range(of: "settings.save()")
    let post = notificationWriter.range(of: "SettingsChangeNotice.post(SettingsChangeNotice.notificationSettings)")
    acaExpect(save != nil && post != nil && save!.lowerBound < post!.lowerBound,
              "the router tells Settings › Notifications after it saves a notification setting")
    acaExpect(!settings.contains("nothing caches a stale copy"), "the bindings' comment no longer claims what was not true")
    let accounts = acaSource(acaServices + "AppControlAccounts.swift")
    let setName = acaSection(accounts, from: "func setName(", to: "func removeName(")
    let removeName = acaSection(accounts, from: "func removeName(", to: "\n    }\n")
    for (label, body) in [("names set", setName), ("names remove", removeName)] {
        let write = body.range(of: "UserDefaults.standard.set(names, forKey: SelfHostedNameRules.defaultsKey)")
        let tell = body.range(of: "SettingsChangeNotice.post(SettingsChangeNotice.selfHostedNames)")
        acaExpect(write != nil && tell != nil && write!.lowerBound < tell!.lowerBound,
                  "\(label) tells Settings › Self-hosted names after it writes")
    }

    let notifications = acaSource(acaViews + "NotificationSettingsView.swift")
    acaExpect(notifications.contains(".onReceive(NotificationCenter.default.publisher(for: SettingsChangeNotice.notificationSettings))")
              && notifications.contains("settings = NotificationManager.shared.settings"),
              "Settings › Notifications reloads its copy when the CLI changes a toggle")
    let toggle = acaSection(notifications, from: "private func toggleRow(", to: "\n    }\n")
    acaExpect(toggle.contains("var current = NotificationManager.shared.settings")
              && toggle.contains("current[keyPath: field] = on") && toggle.contains("current.save()")
              && !toggle.contains("NotificationManager.shared.settings = settings"),
              "a toggle writes only its own field onto the manager's current settings, never the whole old copy")
    let names = acaSource(acaViews + "SelfHostedNamesSettingsView.swift")
    acaExpect(names.contains(".onReceive(NotificationCenter.default.publisher(for: SettingsChangeNotice.selfHostedNames))")
              && names.contains("names = Self.storedNames(defaults)"),
              "Settings › Self-hosted names reloads when the CLI changes a name")
    let update = acaSection(names, from: "private func update(", to: "\n    }\n")
    acaExpect(update.contains("var current = Self.storedNames(defaults)") && update.contains("change(&current)")
              && !names.contains("UserDefaults.standard.set(names,"),
              "Save and Remove change one name on the stored list as it is now, never the whole old copy")
}

/// A3: one usage-history task at a time, across the CLI and Settings.
private func testAppStorageTasksShareOneGate() {
    let gate = acaSource(acaServices + "StorageWorkGate.swift")
    acaExpect(gate.contains("@MainActor\nfinal class StorageWorkGate") && gate.contains("static let shared = StorageWorkGate()"),
              "one shared gate on the main actor")
    let begin = acaSection(gate, from: "func begin(", to: "func end(")
    acaExpect(begin.contains("guard holder == nil else { return nil }"), "a second task is refused while one holds the gate")
    acaExpect(acaSection(gate, from: "func end(", to: "var busyMessage").contains("guard holder == pass else { return }"),
              "only the pass that took the gate gives it back")
    let storage = acaSource(acaServices + "AppControlStorage.swift")
    acaExpect(storage.contains(".failure(.refused(\"storage_busy\", StorageWorkGate.shared.busyMessage))"),
              "the CLI's refusal is storage_busy, exit 4")
    for (function, activity) in [("func createBackup()", "saving a backup"), ("func importBackup(", "importing a backup"),
                                 ("func restoreBackup(", "restoring a backup"), ("func clearHistory()", "clearing usage history")] {
        let body = acaSection(storage, from: function, to: "\n    }\n")
        let take = body.range(of: "guard let pass = StorageWorkGate.shared.begin(\"\(activity)\") else { return storageBusy() }")
        let give = body.range(of: "defer { StorageWorkGate.shared.end(pass) }")
        let firstStatement = body.range(of: "\n        ")
        acaExpect(take != nil && give != nil && firstStatement != nil && take!.lowerBound == firstStatement!.upperBound,
                  "\(function) takes the gate before anything else and gives it back when it finishes")
    }
    let settings = acaSource(acaViews + "SettingsDirectoryView.swift")
    acaExpect(!settings.contains("storageBusy"), "Settings › Storage has no private busy flag of its own any more")
    acaExpect(settings.contains("busy: storageGate.isBusy"), "Settings › Storage shows the shared gate's busy state")
    let work = acaSection(settings, from: "private func performStorageWork(", to: "private func refreshStorageSize()")
    acaExpect(work.contains("guard let pass = storageGate.begin(activity) else {") && work.contains("storageGate.end(pass)"),
              "Settings' download and import take the same gate")
    let clear = acaSection(settings, from: "Button(\"Clear usage history\", role: .destructive) {", to: "Button(\"Cancel\"")
    acaExpect(clear.contains("guard let pass = storageGate.begin(\"clearing usage history\") else {")
              && clear.contains("defer { storageGate.end(pass) }"),
              "Settings' clear takes the gate (the CLI may have started a task while the question was open)")
    let restore = acaSection(settings, from: "restore: {", to: "download: downloadUsageBackup")
    acaExpect(restore.contains("guard let pass = storageGate.begin(\"restoring a backup\") else {")
              && restore.contains("defer { storageGate.end(pass) }"),
              "Settings' restore takes the gate")
}

/// A4/R9: `backups restore --id` keeps the newest-only rule, and its refusal
/// names the rule and the newest id.
private func testAppRestoreByIDKeepsTheNewestOnlyRule() {
    let backups = [BackupRow(id: "usage-2026-10-03-0900", createdAt: nil, sizeBytes: 10),
                   BackupRow(id: "usage-2026-10-02-0900", createdAt: nil, sizeBytes: 10)]
    if case .success(let target) = AppControlBackups.restoreTarget(id: nil, backups: backups) {
        acaExpect(target.id == "usage-2026-10-03-0900", "without --id the newest backup is restored")
    } else {
        acaExpect(false, "without --id the newest backup is restored")
    }
    if case .success(let target) = AppControlBackups.restoreTarget(id: "usage-2026-10-03-0900", backups: backups) {
        acaExpect(target.id == "usage-2026-10-03-0900", "the newest id restores the newest backup")
    } else {
        acaExpect(false, "the newest id restores the newest backup")
    }
    if case .failure(let refusal) = AppControlBackups.restoreTarget(id: "usage-2026-10-02-0900", backups: backups) {
        acaExpect(refusal.code == "backup_not_newest" && refusal.exit == .refused
                  && refusal.message == "usage-2026-10-02-0900 is not the newest backup (usage-2026-10-03-0900); "
                    + "only the newest can be restored. Nothing was restored.",
                  "an older id is refused (exit 4) with the rule and the newest id: \(refusal.message)")
    } else {
        acaExpect(false, "an older id is refused")
    }
    if case .failure(let refusal) = AppControlBackups.restoreTarget(id: "usage-1999", backups: backups) {
        acaExpect(refusal.code == "backup_not_found" && refusal.exit == .notFound && refusal.message.contains("backups list"),
                  "an id no backup has is not found (exit 6)")
    } else {
        acaExpect(false, "an unknown id is refused")
    }
    if case .failure(let refusal) = AppControlBackups.restoreTarget(id: nil, backups: []) {
        acaExpect(refusal.code == "backup_not_found" && refusal.exit == .notFound, "no backup at all is not found")
    } else {
        acaExpect(false, "no backup at all is refused")
    }
    let restore = acaSection(acaSource(acaServices + "AppControlStorage.swift"), from: "func restoreBackup(", to: "func clearHistory()")
    acaExpect(!restore.contains("backup_not_newest") && !restore.contains("no longer the newest"),
              "the app states the refusal only through the Core rule")
    let check = restore.range(of: "AppControlBackups.restoreTarget(id: AppControlArgs.string(args, \"id\"), backups: AppControlBackups.list(at: root))")
    let act = restore.range(of: "VisualizerStorage.restoreLastBackup(at: root)")
    acaExpect(check != nil && act != nil && check!.lowerBound < act!.lowerBound
              && restore.contains("case .failure(let refusal): return .failure(refusal)"),
              "the id is checked before anything is restored")
}

/// A5/R7: `sessions` and `status` read the export through the CLI's own
/// bounded projection: a 300-agent fan-out and 300 sessions are listed
/// (partial past 200 rows), never "unavailable" for their size.
private func testAppSessionsSayWhyAnExportCannotBeListed() {
    // One session running 300 agents (250 live, 50 ended).
    let children = (0..<300).map { index in
        #"{"id":"raw-child-\#(index)","provider":"claude","displayName":"private child \#(index)","status":"\#(index < 250 ? "working" : "dead")","cwd":"/opt/work/someone/child","children":[]}"#
    }.joined(separator: ",")
    let fanOut = acaJSON(#"{"schemaVersion":2,"generatedAt":"2026-10-03T10:00:00Z","sessions":[{"id":"raw-root","provider":"claude","displayName":"visualizer","status":"working","contextFraction":0.5,"children":[\#(children)]}]}"#)
    acaExpect((try? DashboardStateDTO(legacyExport: fanOut, machineName: "This Mac")) == nil,
              "the web dashboard's projection still refuses this export (it is not what the CLI reads)")
    guard let fan = AppControlSessions.rows(export: fanOut, includeEnded: false), fan.rows.count == 1 else {
        acaExpect(false, "a session with 300 children is listed")
        return
    }
    acaExpect(fan.rows[0].agents == 250 && fan.rows[0].project == "visualizer" && fan.rows[0].contextPercent == 50,
              "every running child is counted, none refused: \(fan.rows[0].agents)")

    // 300 sessions: 75 working, 75 available, 75 ended, 75 idle, each with
    // a few children, a path, a goal and a raw id apiece.
    let states = ["working", "available", "dead", "busy-ish"]
    let sessions = (0..<300).map { index in
        let state = states[index % 4]
        let name = index == 7 ? "/opt/work/someone/secret-project" : "project \(index)"
        let kids = (0..<3).map { #"{"id":"raw-kid-\#(index)-\#($0)","status":"working","children":[]}"# }.joined(separator: ",")
        return #"{"id":"raw-session-\#(index)","provider":"\#(index % 2 == 0 ? "claude" : "codex")","displayName":"\#(name)","status":"\#(state)","goalObjective":"secret goal \#(index)","cwd":"/opt/work/someone/secret-project","pid":918273645,"model":"claude-opus-5-5","contextFraction":0.25,"timestamps":{"startedAt":"2026-10-03T09:00:00Z"},"children":[\#(kids)]}"#
    }.joined(separator: ",")
    let crowded = acaJSON(#"{"schemaVersion":2,"generatedAt":"2026-10-03T10:00:00Z","sessions":[\#(sessions)]}"#)
    acaExpect((try? DashboardStateDTO(legacyExport: crowded, machineName: "This Mac")) == nil,
              "the web dashboard's projection refuses 300 sessions too")
    guard let live = AppControlSessions.rows(export: crowded, includeEnded: false),
          let all = AppControlSessions.rows(export: crowded, includeEnded: true) else {
        acaExpect(false, "300 sessions are listed")
        return
    }
    acaExpect(live.rows.count == 225 && all.rows.count == 300 && live.observedAt != nil,
              "every session is read: \(live.rows.count) live, \(all.rows.count) in all")
    let counts = AppControlSessions.counts(live.rows)
    acaExpect(counts.working == 75 && counts.available == 75 && counts.total == 225, "status counts cover every session")
    acaExpect(live.rows.allSatisfy { $0.agents == 3 && $0.machine == "this-mac" && $0.id.hasPrefix("session-") },
              "each row counts its children and has an opaque id")
    acaExpect(all.rows[7].project == "Codex session" && all.rows[8].project == "project 8" && all.rows[7].state == "idle",
              "an unsafe label falls back to the tool's name, as on the web dashboard")
    acaExpect(Set(all.rows.map(\.id)).count == 300, "ids stay distinct")

    acaExpect(live.counts == counts && live.note == nil, "without the app's totals the counts are the rows'")
    let listed = AppControlSessions.listed(live.rows)
    acaExpect(AppControlSessions.rowLimit == 200 && listed.rows.count == 200,
              "past 200 rows the list is cut to 200")
    acaExpect(listed.note == "Only 200 of 225 sessions are listed (working first, then available); the counts cover all 225.",
              "and the answer says so: \(listed.note ?? "no note")")
    let kept = Dictionary(grouping: listed.rows, by: \.state).mapValues(\.count)
    acaExpect(kept["working"] == 75 && kept["available"] == 75 && kept["idle"] == 50,
              "working and available sessions are kept first: \(kept)")
    let positions = listed.rows.compactMap { row in live.rows.firstIndex { $0.id == row.id } }
    acaExpect(positions == positions.sorted(), "the rows kept stay in the export's order")
    let allListed = AppControlSessions.listed(all.rows)
    acaExpect(allListed.rows.count == 200 && !allListed.rows.contains { $0.state == "dead" },
              "with --all, ended sessions are the first left out")
    let few = AppControlSessions.listed(Array(live.rows.prefix(12)))
    acaExpect(few.rows.count == 12 && few.note == nil, "a short list is whole and not partial")

    let result = SessionsResult(observedAt: live.observedAt, counts: counts, sessions: listed.rows, unavailableReason: nil,
                                note: listed.note)
    let encoded = String(data: ControlWire.jsonData(result.json) ?? Data(), encoding: .utf8) ?? ""
    for secret in ["secret", "someone", "raw-session", "raw-kid", "raw-child", "private child", "918273645"] {
        acaExpect(!encoded.contains(secret), "no path, goal, child label or export id reaches the answer (\(secret))")
    }
    acaExpect(SessionsResult(json: result.json) == result, "the capped answer round-trips")

    // Only an export that is not the app's shape is unreadable.
    acaExpect(AppControlSessions.rows(export: acaJSON("not json"), includeEnded: false) == nil
              && AppControlSessions.rows(export: acaJSON(#"{"sessions":"x"}"#), includeEnded: false) == nil
              && AppControlSessions.rows(export: acaJSON(#"{"sessions":[{"id":"a","children":"x"}]}"#), includeEnded: false) == nil,
              "a broken export is unavailable")
    acaExpect(AppControlSessions.rows(export: acaJSON(#"{"generatedAt":"2026-10-03T10:00:00Z"}"#), includeEnded: false)?.rows.isEmpty == true,
              "an export with no sessions is an empty list")
    acaExpect(AppControlSessions.unreadableReason(export: acaJSON("not json")) == "The dashboard export could not be read: it is malformed.",
              "the reason says malformed")

    let router = acaSource(acaServices + "AppControlRouter.swift")
    acaExpect(!router.contains("DashboardStateDTO"), "the router no longer reads the export through the web dashboard's projection")
    let reason = acaSection(router, from: "static func unreadableExportMessage(", to: "\n    }\n")
    acaExpect(reason.contains("AppControlSessions.unreadableReason(export: data)"), "the router's reason is the projection's")
    let sessionsBody = acaSection(router, from: "private func sessions(", to: "private func limits()")
    acaExpect(sessionsBody.contains(".failure(.unavailable(\"state_unavailable\", Self.unreadableExportMessage(data)))"),
              "sessions answers state_unavailable (exit 3) only for an unreadable export")
    acaExpect(sessionsBody.contains("let listed = AppControlSessions.listed(rows, total: counts.total)")
              && sessionsBody.contains("var counts = projected.counts")
              && sessionsBody.contains("counts = AppControlSessions.counts(counts, adding: AppControlSessions.counts(peerRows))")
              && sessionsBody.contains("let note = [listed.note, peerNote].compactMap { $0 }.joined(separator: \" \")")
              && sessionsBody.contains("sessions: listed.rows, unavailableReason: reason,")
              && !sessionsBody.contains("reasons.append(note)")
              && sessionsBody.contains("return .ok(result.json, partial: reason != nil || !note.isEmpty)"),
              "sessions counts every session (the other Mac's too), prints at most 200 and is partial (exit 5) "
              + "with a note, never an unavailable reason, when the list is shorter than the counts")
    let notReady = sessionsBody.range(of: "Self.notReadyMessage")
    let noExport = sessionsBody.range(of: "guard let data = latestExport else {")
    acaExpect(notReady != nil && noExport != nil && noExport!.lowerBound < notReady!.lowerBound
              && acaCount("Self.notReadyMessage", in: sessionsBody) == 1,
              "\"first scan\" is said only while there is no export at all")
    let status = acaSection(router, from: "private func status()", to: "private func statusUsage()")
    acaExpect(status.contains("AppControlSessions.rows(export: data, includeEnded: false, totals: latestTotals)")
              && status.contains("counts = projected.counts") && status.contains("note = projected.note")
              && status.contains("sessionsNote: note")
              && status.contains("reason = Self.unreadableExportMessage(data)") && acaCount("Self.notReadyMessage", in: status) == 1,
              "status counts every session the same way, mirrors the note, and says the same reason when it cannot")
}

/// W5-3 (wave 5): the export the CLI reads is capped — at most 56 root
/// sessions (`ExternalStateRules.rosterForPublication`) and 100 running
/// children per session (`BlobWorldLiveBudget`) — so a real 300-agent
/// fan-out read `agents: 100` and 80 sessions read 56, and nothing said the
/// answer was short. The exporter now hands the exact numbers along in its
/// didPublish notification (memory only), and `sessions`/`status` count
/// from them, with a note when the list is shorter than the counts. This
/// runs the exporter's own two caps on a fixture and reads the result the
/// way the router does.
private func testAppSessionsCountBeyondTheExportCaps() {
    // 70 live roots (30 working, 25 available, 15 idle), 6 ended; the first
    // working one runs 300 agents (260 still running).
    struct Root { let id: String; let status: String; let children: [String] }
    var live: [Root] = []
    for index in 0..<70 {
        let status = index < 30 ? "working" : (index < 55 ? "available" : "idle")
        let children = index == 0 ? (0..<300).map { $0 < 260 ? "working" : "dead" } : ["working", "dead"]
        live.append(Root(id: "root-\(index)", status: status, children: children))
    }
    let dead = (0..<6).map { Root(id: "ended-\($0)", status: "dead", children: ["dead"]) }

    // What the exporter does: the live budget per root, then the clamp.
    var running: [String: Int] = [:]
    func exported(_ root: Root) -> [String: Any] {
        let childLive = root.children.map { $0 != "dead" }
        running[root.id] = childLive.filter { $0 }.count
        let kept = Set(BlobWorldLiveBudget.selection(childLive: childLive, taskLive: []).children)
        let children = root.children.enumerated().compactMap { index, status -> [String: Any]? in
            status == "dead" || kept.contains(index) ? ["id": "\(root.id)-child-\(index)", "status": status] : nil
        }
        return ["id": root.id, "provider": "claude", "displayName": "project \(root.id)", "status": root.status,
                "contextFraction": 0.25, "children": children]
    }
    let publication = ExternalStateRules.rosterForPublication(live: live.map(exported))
    let budget = DomainTiming.Peer.publishedSessionBudget
    // 1.4.6: ended roots are neither published nor counted; only the 70 live roots.
    acaExpect(publication.sessions.count == budget && publication.counted.count == 70,
              "the export carries \(budget) of the 70 live roots")
    let fanChildren = (publication.sessions[0]["children"] as? [[String: Any]]) ?? []
    acaExpect(fanChildren.filter { $0["status"] as? String != "dead" }.count == BlobWorldLiveBudget.limit,
              "and 100 of the 260 running agents")
    let export = (try? JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "generatedAt": "2026-10-04T10:00:00Z",
                                                               "sessions": publication.sessions])) ?? Data()
    let totals = SessionExportTotals(
        rootStatuses: publication.counted.map { $0["status"] as? String ?? "" },
        published: publication.sessions.map { (($0["id"] as? String) ?? "", running[($0["id"] as? String) ?? ""] ?? 0) })

    // Before: the export alone undercounts and says nothing.
    guard let capped = AppControlSessions.rows(export: export, includeEnded: false) else {
        acaExpect(false, "the capped export is read")
        return
    }
    acaExpect(capped.rows.count == budget && capped.counts.total == budget && capped.rows[0].agents == 100
              && capped.note == nil, "without the totals: 56 sessions and 100 agents, and no note (the old answer)")

    // With the totals: every agent, every session, and a note.
    guard let full = AppControlSessions.rows(export: export, includeEnded: false, totals: totals),
          let all = AppControlSessions.rows(export: export, includeEnded: true, totals: totals) else {
        acaExpect(false, "the export is read with its totals")
        return
    }
    acaExpect(full.rows.count == budget && full.rows[0].agents == 260 && full.rows[1].agents == 1,
              "a row's agents are its full running count (got \(full.rows[0].agents))")
    acaExpect(full.counts == SessionCounts(working: 30, available: 25, total: 70),
              "the counts cover every live session (got \(full.counts))")
    let note = "Only 56 of 70 sessions are listed (this Mac's dashboard export carries at most 56 of its sessions); the counts cover all 70."
    acaExpect(full.note == note, "and the note says how many are listed: \(full.note ?? "no note")")
    acaExpect(all.counts == SessionCounts(working: 30, available: 25, total: 70) && all.note == note,
              "--all adds nothing: ended sessions are no longer exported or counted (got \(all.counts))")

    // `sessions` lists what it has, with the same note; partial, not unavailable.
    let listed = AppControlSessions.listed(full.rows, total: full.counts.total)
    acaExpect(listed.rows.count == budget && listed.note == note, "the listed answer carries the note")
    let result = SessionsResult(observedAt: full.observedAt, counts: full.counts, sessions: listed.rows,
                                unavailableReason: nil, note: listed.note)
    acaExpect(SessionsResult(json: result.json) == result && (result.json["note"] as? String) == note
              && result.json["unavailableReason"] is NSNull, "the note has its own field and round-trips")
    let style = VisualizerCLIRender.Style(now: Date(timeIntervalSince1970: 1_790_000_000),
                                          timeZone: TimeZone(identifier: "America/New_York")!)
    let human = VisualizerCLIRender.human(commandID: "sessions.list", result: result.json, style: style) ?? ""
    acaExpect(human.contains("\n" + note + "\n") && !human.contains("Unavailable"),
              "the human answer prints the note as a note, never as \"Unavailable:\":\n\(human.prefix(400))")
    let status = StatusResult(app: AppInfo(version: "1", build: "1", bundleIdentifier: nil), sessions: full.counts,
                              sessionsUnavailableReason: nil, sessionsNote: full.note, limits: [], balances: [],
                              listeners: [], keys: KeyCounts(dashboard: 0, peer: 0, requireKeyOnThisMac: false),
                              usage: StatusUsage(today: nil, last7Days: nil, unavailableReason: nil))
    acaExpect(StatusResult(json: status.json) == status && (status.json["sessionsNote"] as? String) == note,
              "status mirrors the note as sessionsNote")
    let statusText = VisualizerCLIRender.human(commandID: "status", result: status.json, style: style) ?? ""
    acaExpect(statusText.contains("30 working · 25 available · 70 total") && statusText.contains(note)
              && !statusText.contains("unavailable (Only"), "status prints the full counts and the note:\n\(statusText)")

    // With the other Mac's rows the note counts both Macs.
    let both = AppControlSessions.counts(full.counts, adding: SessionCounts(working: 1, available: 1, total: 3))
    let withPeer = AppControlSessions.listed(full.rows + Array(capped.rows.prefix(3)), total: both.total)
    acaExpect(both == SessionCounts(working: 31, available: 26, total: 73)
              && withPeer.note == "Only 59 of 73 sessions are listed (this Mac's dashboard export carries at most 56 of its sessions); the counts cover all 73.",
              "the other Mac's rows add to the counts and the list: \(withPeer.note ?? "no note")")

    // A whole export says nothing; totals that do not match this export
    // never count fewer than its rows.
    let small = ExternalStateRules.rosterForPublication(live: Array(live.prefix(5)).map(exported))
    let smallExport = (try? JSONSerialization.data(withJSONObject: ["sessions": small.sessions])) ?? Data()
    let smallTotals = SessionExportTotals(rootStatuses: small.counted.map { $0["status"] as? String ?? "" },
                                          published: small.sessions.map { (($0["id"] as? String) ?? "", 0) })
    let whole = AppControlSessions.rows(export: smallExport, includeEnded: false, totals: smallTotals)
    acaExpect(whole?.counts == SessionCounts(working: 5, available: 0, total: 5) && whole?.note == nil,
              "an export the cap did not touch is whole, with no note")
    let stale = AppControlSessions.rows(export: export, includeEnded: false,
                                        totals: SessionExportTotals(rootSessions: ["working": 2], runningChildren: [:]))
    acaExpect(stale?.counts == capped.counts && stale?.note == nil, "mismatched totals are not believed")

    // The totals never reach the export, the disk or the wire.
    acaExpect(!((SessionExportTotals.self as Any) is Encodable.Type), "the totals cannot be encoded")
    let exporter = acaSource(acaServices + "ExternalStateExporter.swift")
    let post = acaSection(exporter, from: "NotificationCenter.default.post(", to: ")\n")
    acaExpect(post.contains("SessionExportTotals.userInfoKey: sessionTotals"),
              "the exporter hands the totals along in the didPublish notification")
    acaExpect(acaCount("sessionTotals", in: exporter) == 2, "and uses them nowhere else")
    acaExpect(exporter.contains("rootStatuses: publication.counted.map(\\.status)")
              && exporter.contains("published: publication.sessions.map { ($0.id, runningChildren[$0.id] ?? 0) }"),
              "every root before the clamp, each published root's running children before the budget")
    acaExpect(exporter.contains("runningChildren[session.id] = max(runningChildren[session.id] ?? 0, childLive.filter { $0 }.count)")
              && exporter.contains("childLive: childLive,"),
              "the running count is taken from the very statuses the live budget trims")
    let exportState = acaSection(exporter, from: "private struct ExportState", to: "\n    }\n")
    let stateBuild = acaSection(exporter, from: "let state = ExportState(", to: "let encoder = JSONEncoder()")
    acaExpect(!exportState.isEmpty && !stateBuild.isEmpty, "the export's shape and its build are found")
    for text in [exportState, stateBuild] {
        acaExpect(!text.contains("runningChildren") && !text.contains("SessionExportTotals") && !text.contains("sessionTotals"),
                  "the export itself never carries the totals")
    }
    let router = acaSource(acaServices + "AppControlRouter.swift")
    acaExpect(router.contains("let totals = note.userInfo?[SessionExportTotals.userInfoKey] as? SessionExportTotals")
              && router.contains("self.latestExport = data\n                self.latestTotals = totals"),
              "the router keeps the totals with the export they came with")
    acaExpect(acaCount("totals: latestTotals", in: router) == 2, "status and sessions both read them")
}

/// A7: `providers refresh <unknown>` is a usage error, not a refresh of nothing.
private func testAppProvidersRefreshRefusesUnknownNames() {
    let accounts = acaSource(acaServices + "AppControlAccounts.swift")
    acaExpect(accounts.contains("static let refreshableProviders: Set<String> = [\"deepseek\", \"openrouter\", \"nous\", \"all\"]"),
              "refresh names the providers it takes")
    let refresh = acaSection(accounts, from: "func refreshProviders(", to: "let deepSeek = DeepSeekBalanceCoordinator.shared")
    acaExpect(refresh.contains("guard Self.refreshableProviders.contains(which) else {")
              && refresh.contains(".failure(.usage(\"invalid_value\", \"providers refresh takes deepseek, openrouter, nous or all;"),
              "an unknown provider is invalid_value (exit 2) before anything is refreshed")
}

/// A8/R8: revoking a key that is already revoked answers ok, changed false,
/// through the store's own retry-safe revoke; the listeners rebind only when
/// a key was revoked now.
private func testAppKeyRevokeIsSafeToRepeat() {
    // The router answers `KeyChangeResult(services.revokeAccessKey(name:))`,
    // and the controller answers the store's `revokeIfNeeded(name:)`: run
    // that same chain against a real store, twice.
    acaWithTempRoot { root in
        let folder = root.appendingPathComponent("keys", isDirectory: true)
        _ = mkdir(folder.path, 0o700)
        let store = AccessKeyStore(directory: folder)
        var changes = 0
        let token = store.addObserver { changes += 1 }
        defer { store.removeObserver(token) }
        _ = try? store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
        let afterCreate = changes
        func answer(_ name: String) -> ControlReply {
            do {
                return .ok(KeyChangeResult(try store.revokeIfNeeded(name: name)).json)
            } catch let error as AccessKeyError {
                return .failure(.from(error))
            } catch {
                return .failure(.failed("store_unavailable", "The key list could not be saved."))
            }
        }
        guard case .ok(let first, _) = answer("phone"), let firstResult = KeyChangeResult(json: first) else {
            acaExpect(false, "the first revoke answers ok")
            return
        }
        acaExpect(firstResult.changed && firstResult.note == nil && firstResult.key.state == "revoked",
                  "the first revoke changes the key")
        acaExpect(changes == afterCreate + 1, "the first revoke tells the listeners")
        guard case .ok(let second, _) = answer("phone"), let secondResult = KeyChangeResult(json: second) else {
            acaExpect(false, "revoking twice answers ok, not key_not_found")
            return
        }
        acaExpect((second["changed"] as? Bool) == false && (second["note"] as? String) == "already revoked"
                  && secondResult.key.name == "phone" && secondResult.key.state == "revoked",
                  "revoking twice answers ok with changed false and \"already revoked\"")
        acaExpect(changes == afterCreate + 1, "a repeated revoke changes nothing, so nothing rebinds")
        if case .failure(let failure) = answer("tablet") {
            acaExpect(failure.code == "key_not_found" && failure.exit == .notFound, "a name no key ever had is not found (exit 6)")
        } else {
            acaExpect(false, "a name no key ever had is refused")
        }
        store.flush()
    }
    let services = acaSource(acaServices + "ExternalServices.swift")
    let controller = acaSection(services, from: "func revokeAccessKey(name: String)", to: "func renameAccessKey(")
    acaExpect(controller.contains("throws -> AccessKeyRevocation")
              && controller.contains("let revocation = try accessKeys.revokeIfNeeded(name: name)")
              && controller.contains("if revocation.changed { refreshKeyedListeners() }")
              && !controller.contains("accessKeys.revoke(name:"),
              "the app revokes through revokeIfNeeded and rebinds the listeners only when something changed")
    let accounts = acaSource(acaServices + "AppControlAccounts.swift")
    let revoke = acaSection(accounts, from: "func revokeKey(", to: "func renameKey(")
    acaExpect(revoke.contains("return .ok(KeyChangeResult(try services.revokeAccessKey(name: name)).json)"),
              "the router answers KeyChangeResult(revocation)")
    acaExpect(!accounts.contains("result[\"changed\"]") && !accounts.contains("result[\"note\"]")
              && !accounts.contains("alreadyRevoked(") && !accounts.contains("accessKeyList(includeRevoked: true))"),
              "the router no longer patches the answer's JSON or searches the revoked keys itself")
}

/// R12 (wave 4) and W5-2 (wave 5): every hint the app gives that suggests
/// `keys create` — the require-key warnings, `doctor`'s key steps, and its
/// step for a network closed for want of a key — renders through the one
/// Core helper (`AccessKeyHints`) and gives only the private-file form in
/// the home folder, with the sentence that the person opens the file.
/// Wave 4's `AppControlKeyHints` wrote `> key.txt` in the current folder,
/// beside a bare `keys create NAME`.
private func testAppKeyHintsSendSecretsToAPrivateFile() {
    var hints: [(scope: String, text: String)] = zip(["dashboard", "peer"],
        AppControlListeners.requireKeyWarnings(missing: AccessKeyScope.allCases)).map { ($0, $1) }
    let missing = AppControlDoctor.keysCheck(KeyCounts(dashboard: 0, peer: 1, requireKeyOnThisMac: true),
                                             recoveryNote: nil)
    let recovered = AppControlDoctor.keysCheck(KeyCounts(dashboard: 0, peer: 0, requireKeyOnThisMac: false),
                                               recoveryNote: "The key file was unreadable.")
    hints += [("dashboard", missing.humanStep ?? ""), ("SCOPE", recovered.humanStep ?? "")]
    func listener(_ name: String, reason: String) -> ListenerStatus {
        ListenerStatus(name: name, enabled: true, port: 28_077, running: true, loopbackAddresses: ["127.0.0.1"],
                       networks: [NetworkReach(network: "tailscale", wanted: true, open: false, addresses: [],
                                               closedReason: reason)],
                       acceptedKeys: 0, failure: nil)
    }
    let closed = AppControlDoctor.listenerChecks([listener("dashboard", reason: "no_key"), listener("otherMac", reason: "no_key"),
                                                  listener("dashboard", reason: "no_address")])
    acaExpect(closed.count == 3 && closed.allSatisfy { $0.status == "warning" }, "a closed network is a warning")
    hints += [("dashboard", closed[0].humanStep ?? ""), ("peer", closed[1].humanStep ?? "")]
    acaExpect(closed[2].humanStep == nil, "a network closed for another reason suggests no key")
    acaExpect(hints.count == 6, "six hints")
    for hint in hints {
        acaExpect(hint.text.contains(AccessKeyHints.privateFileCommand(scope: hint.scope))
                  && hint.text.hasSuffix(AccessKeyHints.secretSentence),
                  "a create-key hint gives the private-file form and its sentence: \(hint.text)")
        acaExpect(acmBareKeysCreate(hint.text).isEmpty, "and never the bare command: \(hint.text)")
        acaExpect(!hint.text.contains("key.txt)") && hint.text.contains("\"$HOME/visualizer-NAME-key.txt\""),
                  "the file is in the home folder, never the current one: \(hint.text)")
        acaExpect(hint.text.contains("--scope \(hint.scope) --yes > "),
                  "the hint carries --yes, which a key needs (#192): \(hint.text)")
    }

    // ONE helper: no other source builds a create-key hint. Settings' own
    // words for people (Views) are not hints; the command table's usage
    // example (`visualizer keys create phone --scope dashboard`) is not one.
    let helperFile = "Sources/ClaudeVisualizerCore/AccessKeyHints.swift"
    acaExpect(acaSource(helperFile).contains("public enum AccessKeyHints {"), "the hint helper exists")
    var scanned = 0
    for folder in ["Sources/ClaudeVisualizerCore", "Sources/VisualizerControlHost", "Sources/VisualizerUsageCLI",
                   "visualizer/visualizer/ClaudeVisualizer/Services"] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: acaRoot.appendingPathComponent(folder).path)) ?? []
        for name in names where name.hasSuffix(".swift") && "\(folder)/\(name)" != helperFile {
            scanned += 1
            for line in acaSource("\(folder)/\(name)").components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                for spelling in ["keys create NAME", "keys create \\(", "key.txt", "umask 077", "AppControlKeyHints",
                                 "keysCreatePrivateFile", "keysCreateHint"] {
                    acaExpect(!line.contains(spelling),
                              "a create-key hint is written only through AccessKeyHints (\(folder)/\(name)): \(trimmed)")
                }
            }
        }
    }
    acaExpect(scanned > 100, "every source file was scanned (\(scanned))")
    let render = acaSource("Sources/ClaudeVisualizerCore/VisualizerCLIRender.swift")
    let rules = acaSource("Sources/ClaudeVisualizerCore/AppControlRules.swift")
    let host = acaSource("Sources/VisualizerControlHost/HostState.swift")
    // Render: the --help note, the empty key list, the closed network, and
    // `commands --json`'s keys.create descriptor.
    acaExpect(acaCount("AccessKeyHints.create(", in: render) == 4 && acaCount("AccessKeyHints.create(", in: rules) == 5 // #192: the api-read hint is gone
              && host.contains("\"until one exists. \" + AccessKeyHints.create(scope: scope.rawValue)"),
              "the --help note, the empty key list, the closed network, commands --json, the app's hints and the test host all use it")
}

/// R10: Settings › Storage measures again whenever a usage-history task
/// finishes, including a CLI task that takes and gives back the gate within
/// one main-actor turn (where `isBusy` never visibly changes).
private func testSettingsStorageMeasuresAgainWhenATaskFinishes() {
    let gate = acaSource(acaServices + "StorageWorkGate.swift")
    acaExpect(gate.contains("private(set) var finishedTasks = 0"), "the gate counts finished tasks")
    let end = acaSection(gate, from: "func end(", to: "var busyMessage")
    let guardLine = end.range(of: "guard holder == pass else { return }")
    let bump = end.range(of: "finishedTasks &+= 1")
    acaExpect(guardLine != nil && bump != nil && guardLine!.upperBound <= bump!.lowerBound,
              "only the pass that held the gate counts a finished task")
    let settings = acaSource(acaViews + "SettingsDirectoryView.swift")
    let storage = acaSection(settings, from: "private var storageSettings: some View", to: "private func downloadUsageBackup()")
    acaExpect(storage.contains(".task { refreshStorageSize() }")
              && storage.contains(".onChange(of: storageGate.finishedTasks) { _, _ in refreshStorageSize() }"),
              "Settings › Storage measures on opening and again after every finished task (from Settings or the CLI)")
}

/// A9: an edited weekly archive cannot crash the app through `history`.
private func testAppHistoryNeverTrapsOnArchiveValues() {
    let router = acaSource(acaServices + "AppControlRouter.swift")
    let history = acaSection(router, from: "private func history(", to: "// MARK: - Other Mac")
    acaExpect(!history.contains("Int64((") && !history.contains("Int(snapshot.") && !history.contains("usd(micros: Int64"),
              "history converts no archive value with a trapping initializer")
    acaExpect(history.contains("AppControlHistoryValues.costUSD($0)") && history.contains("snapshot.knownTotalCost")
              && history.contains("AppControlHistoryValues.seconds(snapshot.totalActiveTime)")
              && history.contains("AppControlHistoryValues.count(snapshot.totalTokens)"),
              "every archive number goes through a checked conversion")
    let values = acaSection(router, from: "nonisolated enum AppControlHistoryValues", to: "@MainActor\nfinal class AppControlHost")
    acaExpect(values.contains("dollars.isFinite, dollars >= 0, dollars <= maximumCostUSD")
              && values.contains("Int64(exactly: (dollars * 1_000_000).rounded())")
              && values.contains("interval.isFinite, interval >= 0, interval <= maximumSeconds")
              && values.contains("Int(exactly: interval.rounded(.down))"),
              "finite, in range and exact, or null")
    // The largest cost that passes stays far inside micro-dollar arithmetic.
    acaExpect(AppControlMoney.usd(micros: 1_000_000_000 * 1_000_000) == "1000000000.00",
              "a billion dollars prints without overflow")
    acaExpect(values.contains("static let maximumCostUSD = 1_000_000_000.0"), "the cost ceiling is a billion dollars")
}

/// Review pass 1, finding 5: the current-week snapshot, its detail view and the
/// control history keep unknown cost availability instead of a partial subtotal.
/// Source-shape check; the Mac runtime check is still pending.
private func testCurrentWeekSnapshotKeepsUnknownCostAvailability() {
    let snapshot = acaSource("visualizer/visualizer/ClaudeVisualizer/Models/WeeklySnapshot.swift")
    let live = acaSection(snapshot, from: "static func fromLive(", to: "// MARK: - Factory: Archive")
    acaExpect(snapshot.contains("var totalCostIsKnown: Bool? = nil")
              && snapshot.contains("var knownTotalCost: Double? { totalCostIsKnown == false ? nil : totalCost }"),
              "archives without availability evidence keep their stored number; only an explicit false hides it")
    acaExpect(live.components(separatedBy: "totalCostIsKnown: scanner.knownWeeklyCost(").count - 1 == 4,
              "every live branch (Claude, Hermes, Codex/OpenCode, OpenCode week) carries ledger availability")
    let detail = acaSource("visualizer/visualizer/ClaudeVisualizer/Views/WeeklyDetailView.swift")
    acaExpect(detail.contains("snapshot.knownTotalCost.map { formatCost($0) } ?? \"—\"")
              && detail.contains("snapshot.knownTotalCost.map { $0 - prevCost }")
              && !detail.contains("formatCost(snapshot.totalCost)"),
              "detail cost and the previous-week delta are unavailable, not a partial subtotal")
    let router = acaSource(acaServices + "AppControlRouter.swift")
    let history = acaSection(router, from: "private func history(", to: "// MARK: - Other Mac")
    acaExpect(history.contains("snapshot.knownTotalCost.flatMap { AppControlHistoryValues.costUSD($0) }"),
              "control history exports null cost for an unavailable current week")
}

// MARK: - Pure rules

private func testAppQueryMappingAndAnswers() {
    let usageArgs: [String: Any] = ["grain": "day", "from": "2026-09-01", "to": "2026-09-07",
                                    "source": ["claude-code.transcript_usage.v1"], "group": ["model", "provider"],
                                    "page-size": "50"]
    let parameters = AppControlQuery.parameters(for: "usage", args: usageArgs)
    acaExpect(parameters.map(\.0) == ["grain", "from", "to", "source", "group", "group", "page-size"],
              "usage arguments become the read-only API's own parameters, repeatable ones repeated")
    if case .success(let request) = AppControlQuery.request(for: "usage", args: usageArgs) {
        acaExpect(request.route == .usage && request.periodTo == "2026-09-07" && request.groupings.count == 2,
                  "usage parses into the read-only query service's own request")
    } else {
        acaExpect(false, "a valid usage question parses")
    }
    if case .success(let request) = AppControlQuery.request(for: "series", args: ["grain": "day", "last": "7"]) {
        acaExpect(request.route == .usageSeries && request.last == 7, "series --last 7 parses")
    } else {
        acaExpect(false, "a valid series question parses")
    }
    if case .failure(let failure) = AppControlQuery.request(for: "usage", args: ["grain": "fortnight"]) {
        acaExpect(failure.exit == .usage, "a malformed usage question is a usage error (exit 2)")
    } else {
        acaExpect(false, "a malformed usage question is refused")
    }
    if case .failure(let failure) = AppControlQuery.request(for: "reports.show", args: ["token": "../../x"]) {
        acaExpect(failure.exit == .usage && failure.code == "invalid_value", "reports show refuses a non-token")
    } else {
        acaExpect(false, "reports show refuses a non-token")
    }
    if case .failure(let failure) = AppControlQuery.request(for: "keys.list", args: [:]) {
        acaExpect(failure.code == "unknown_command", "only the five query commands map to queries")
    }

    let partial = ReadOnlyQueryResponse(status: 200, contentType: "application/json",
                                        body: acaJSON(#"{"outcome":"partial","rows":[]}"#))
    if case .ok(let result, let isPartial) = AppControlQuery.reply(partial) {
        acaExpect(isPartial && (QueryDocumentResult(json: result)?.document["outcome"] as? String) == "partial",
                  "a partial answer passes the document through unchanged and flags exit 5")
    } else {
        acaExpect(false, "a served answer is ok")
    }
    let complete = ReadOnlyQueryResponse(status: 200, contentType: "application/json",
                                         body: acaJSON(#"{"outcome":"ok","coverage":{"state":"complete"}}"#))
    if case .ok(_, let isPartial) = AppControlQuery.reply(complete) {
        acaExpect(!isPartial, "a complete answer is exit 0")
    }
    for (status, kind, exit) in [(400, ReadOnlyQueryErrorKind.invalid, VisualizerExit.usage),
                                 (503, .unavailable, .unavailable)] {
        let refused = ReadOnlyQueryResponse(status: status, contentType: "application/json", body: Data("{}".utf8),
                                            error: ReadOnlyQueryError(kind: kind, code: "some_code"))
        if case .failure(let failure) = AppControlQuery.reply(refused) {
            acaExpect(failure.exit == exit && failure.code == "some_code", "HTTP \(status) maps to exit \(exit.rawValue)")
        } else {
            acaExpect(false, "HTTP \(status) is a failure")
        }
    }
    acaExpect(AppControlQuery.failure(for: nil, status: 404).exit == .notFound
              && AppControlQuery.failure(for: nil, status: 429).exit == .refused,
              "not found and rate limits keep their CLI exit codes")

    let series: [String: Any] = [
        "periods": ["2026-09-28", "2026-09-29", "2026-09-30"],
        "totals": [
            ["period": "2026-09-28", "tokens": ["totalTokens": 1_000],
             "moneyMicrosByKind": ["actualAPI": 0, "estimatedAPI": 1_250_000, "subscriptionAPIEquivalent": 500_000]],
            ["period": "2026-09-30", "tokens": ["totalTokens": 234],
             "moneyMicrosByKind": ["actualAPI": 10_000, "estimatedAPI": 4_999, "subscriptionAPIEquivalent": 0]],
        ],
        "coverage": ["state": "partial"],
    ]
    let summaries = AppControlQuery.usageSummaries(seriesDocument: series)
    acaExpect(summaries.today?.totalTokens == 234 && summaries.last7Days?.totalTokens == 1_234,
              "today is the last period; the week sums every period")
    acaExpect(summaries.last7Days?.moneyUSDByKind == ["actual_api": "0.01", "estimated_api": "1.25",
                                                       "subscription_api_equivalent": "0.50"]
              && summaries.today?.moneyUSDByKind["estimated_api"] == "0.00",
              "money is decimal dollars under the keys the CLI renders")
    acaExpect(summaries.today?.partial == true, "partial coverage is carried")
    acaExpect(AppControlQuery.usageSummaries(seriesDocument: [:]).today == nil, "no document means unavailable, never zero")
}

private func testAppSessionsAndLiveRowsAreProjectedPrivately() {
    let export = """
    {"schemaVersion":2,"machineName":"Studio","generatedAt":"2026-10-03T10:00:00Z",
     "counts":{"total":3,"active":1,"available":1,"dead":1},
     "sessions":[
      {"id":"raw-session-1","provider":"claude","displayName":"visualizer","status":"working",
       "operationalState":"working","contextFraction":0.42,"model":"claude-opus-5-5",
       "cwd":"/opt/work/someone/secret-project",
       "timestamps":{"startedAt":"2026-10-03T09:00:00Z","lastActiveAt":"2026-10-03T09:59:00Z"},
       "children":[{"id":"c1","provider":"claude","displayName":"helper","status":"working","children":[]},
                   {"id":"c2","provider":"claude","displayName":"done","status":"dead","children":[]}]},
      {"id":"raw-session-2","provider":"codex","displayName":"voice hub","status":"available",
       "operationalState":"free","contextFraction":0.01,"children":[]},
      {"id":"raw-session-3","provider":"hermes","displayName":"old","status":"dead","children":[]}
     ]}
    """
    guard let projected = AppControlSessions.rows(export: acaJSON(export), includeEnded: false),
          let everything = AppControlSessions.rows(export: acaJSON(export), includeEnded: true) else {
        acaExpect(false, "a real-shaped export projects")
        return
    }
    acaExpect(projected.rows.count == 2 && everything.rows.count == 3, "ended sessions are listed only with --all")
    let first = projected.rows[0]
    acaExpect(first.harness == "claude" && first.project == "visualizer" && first.state == "working"
              && first.agents == 1 && first.contextPercent == 42 && first.machine == "this-mac"
              && first.startedAt != nil && first.lastActiveAt != nil,
              "a row carries the tool, the dashboard label, the state and the running agents")
    acaExpect(first.id.hasPrefix("session-") && !first.id.contains("raw-session"),
              "session ids are opaque, never the transcript id")
    let encoded = String(data: ControlWire.jsonData(SessionsResult(observedAt: projected.observedAt,
                                                                   counts: AppControlSessions.counts(everything.rows),
                                                                   sessions: everything.rows,
                                                                   unavailableReason: nil).json) ?? Data(),
                         encoding: .utf8) ?? ""
    acaExpect(!encoded.contains("secret-project") && !encoded.contains("raw-session") && !encoded.contains("someone"),
              "no path or raw id reaches the answer")
    let counts = AppControlSessions.counts(everything.rows)
    acaExpect(counts.working == 1 && counts.available == 1 && counts.total == 3, "counts describe the rows listed")
    acaExpect(AppControlSessions.rows(export: acaJSON("not json"), includeEnded: false) == nil, "a broken export is unavailable")
    acaExpect(AppControlSessions.state("unknown") == "idle" && AppControlSessions.state(nil) == "idle",
              "an unreported state reads as idle")

    let blobs = AppControlSessions.blobCounts(export: acaJSON(export))
    acaExpect(blobs == BlobCounts(working: 1, available: 0, idle: 1, total: 2),
              "Blob World counts working blobs, available blobs holding context, and idle ones")

    let peerExport = """
    {"schemaVersion":2,"machineName":"Laptop","sessions":[
      {"id":"peer-raw-1","provider":"codex","displayName":"api","status":"working","contextFraction":0.5,
       "children":[{"id":"k","status":"working"}],
       "timestamps":{"startedAt":"2026-10-03T08:00:00Z"}}]}
    """
    if let state = try? PeerState.decode(acaJSON(peerExport)) {
        let rows = AppControlSessions.peerRows(state.sessions, machine: "Laptop", includeEnded: false)
        acaExpect(rows.count == 1 && rows[0].machine == "Laptop" && rows[0].harness == "codex" && rows[0].agents == 1
                  && rows[0].contextPercent == 50 && rows[0].id.hasPrefix("peer-") && !rows[0].id.contains("peer-raw"),
                  "the other Mac's rows carry its name and an id hashed on this Mac")
        acaExpect(rows[0].id == AppControlSessions.peerRows(state.sessions, machine: "Laptop", includeEnded: false)[0].id,
                  "a peer row's id is stable while the app runs")
    } else {
        acaExpect(false, "a peer export decodes")
    }

    let live = """
    {"generatedAt":"2026-10-03T10:00:00Z","sessions":[],"counts":{"active":0,"available":0},
     "rateLimits":{"claude":{"fiveHour":{"usagePercent":40,"isStale":false,"observedAt":"2026-10-03T09:58:00Z",
                                          "resetsAt":"2026-10-03T12:00:00Z"}}},
     "balances":{"deepseek":{"observedAt":"2026-10-03T09:00:00Z","amounts":[{"currency":"USD","total":"7.88"}]}}}
    """
    if let snapshot = ReadOnlyLiveSnapshot(export: acaJSON(live)) {
        let limits = AppControlLiveRows.limits(snapshot)
        acaExpect(limits.count == 1 && limits[0].provider == "claude" && limits[0].window == "five_hour"
                  && limits[0].usedPercent == 40 && limits[0].freshness == "fresh" && limits[0].resetsAt != nil,
                  "limits come from the sanitized live snapshot")
        let balances = AppControlLiveRows.balances(snapshot)
        acaExpect(balances.count == 1 && balances[0].amounts == [CLIAmount(currency: "USD", total: "7.88")]
                  && balances[0].observedAt != nil,
                  "balances keep their decimal strings")
    } else {
        acaExpect(false, "a live export parses")
    }
}

private func testAppListenerWordsAndKeyGuides() {
    let closed = ListenerStatus(name: "dashboard", enabled: true, port: 8077, running: true, loopbackAddresses: ["127.0.0.1"],
                                networks: [NetworkReach(network: "lan", wanted: false, open: false, addresses: [],
                                                        closedReason: "switch_off"),
                                           NetworkReach(network: "tailscale", wanted: true, open: false, addresses: [],
                                                        closedReason: "no_key")],
                                acceptedKeys: 0, failure: nil)
    let off = ListenerStatus(name: "otherMac", enabled: false, port: 1, running: false, loopbackAddresses: [],
                             networks: [NetworkReach(network: "lan", wanted: true, open: false, addresses: [],
                                                     closedReason: "listener_off")],
                             acceptedKeys: 0, failure: nil)
    let broken = ListenerStatus(name: "blobWorld", enabled: true, port: 1, running: false, loopbackAddresses: [],
                                networks: [], acceptedKeys: nil, failure: "Port in use.")
    let warnings = AppControlListeners.warnings([closed, off, broken])
    acaExpect(warnings == ["The web dashboard is closed on Tailscale: Create a key first.",
                           "Blob World is on but not running: Port in use."],
              "a wanted network that is closed says why in words; an off listener says nothing")
    let requireKey = AppControlListeners.requireKeyWarnings(missing: [.peer])
    acaExpect(requireKey.count == 1 && requireKey[0].contains("--scope peer --yes") && requireKey[0].contains("keys create"),
              "turning on require-key with no peer key warns and names the fix")

    let tailscaleURL = ListenerURL(network: .tailscale, url: URL(string: "http://100.101.102.103:8077/")!)
    let open = AppControlListeners.dashboardGuide(
        enabled: true, urls: [tailscaleURL],
        networks: [NetworkReach(network: "tailscale", wanted: true, open: true, addresses: ["100.101.102.103"], closedReason: nil)])
    acaExpect(open.urls == [DashboardURL(network: "tailscale", url: "http://100.101.102.103:8077/login")]
              && open.closedReasons.isEmpty && open.nextSteps.contains { $0.contains("enter the secret") },
              "the phone flow prints the login address and the one step left")
    let dashboardOff = AppControlListeners.dashboardGuide(enabled: false, urls: [], networks: [])
    acaExpect(dashboardOff.closedReasons == ["The web dashboard is off."]
              && dashboardOff.nextSteps.contains("Turn it on: visualizer network dashboard on")
              && dashboardOff.nextSteps.contains { $0.contains("network dashboard tailscale on") },
              "an off dashboard says how to turn it on and open it")
    let noAddress = AppControlListeners.dashboardGuide(
        enabled: true, urls: [],
        networks: [NetworkReach(network: "tailscale", wanted: true, open: false, addresses: [], closedReason: "no_address")])
    acaExpect(noAddress.closedReasons.first?.hasPrefix("Tailscale:") == true
              && noAddress.nextSteps.contains { $0.contains("Start Tailscale") },
              "a missing Tailscale address says to start Tailscale")
    let peer = AppControlListeners.peerGuide(sharingOn: false)
    acaExpect(peer.nextSteps.contains { $0.contains("visualizer peer key set") }
              && peer.nextSteps.contains { $0.contains("1.3.26") && $0.contains("Shared access token") }
              && peer.nextSteps.contains { $0.contains("one key per direction") }
              && peer.nextSteps.contains { $0.contains("network other-machines tailscale on") },
              "peer keys explain both pairings: new with new, and new with a 1.3.26 Mac")
    acaExpect(!AppControlListeners.peerGuide(sharingOn: true).nextSteps.contains { $0.contains("network other-machines") || $0.contains("network other-mac") },
              "sharing already on needs no step for it")
}

private func testAppDoctorChecks() {
    acaExpect(AppControlDoctor.notificationsCheck("authorized").status == "ok"
              && AppControlDoctor.notificationsCheck("denied").status == "action_needed"
              && AppControlDoctor.notificationsCheck("denied").humanStep?.contains("System Settings") == true
              && AppControlDoctor.notificationsCheck("notDetermined").humanStep?.contains("Allow") == true
              && AppControlDoctor.notificationsCheck("weird").status == "unknown",
              "notifications report the permission and the click a person makes")
    let keychain = AppControlDoctor.keychainCheck(pendingImports: ["peer"], machineKeys: [], providerKeyReadsKnown: false)
    acaExpect(keychain.area == "keychain" && keychain.status == "action_needed"
              && keychain.humanStep?.contains("Keychain Access") == true
              && keychain.humanStep?.contains("reopen") == true,
              "a pending legacy import needs access before a restart")
    let additional = AppControlDoctor.keychainCheck(pendingImports: [], machineKeys: [.ready, .missing, .approvalNeeded],
                                                     providerKeyReadsKnown: true)
    acaExpect(additional.status == "action_needed" && additional.summary.contains("approval")
              && additional.humanStep?.contains("Settings › Connections") == true
              && additional.humanStep?.contains("select the machine by name") == true
              && additional.humanStep?.contains("Retry saved key") == true
              && additional.humanStep?.contains("Always Allow") == false,
              "a denied additional machine is actionable even with a healthy first machine")
    let combined = AppControlDoctor.keychainCheck(pendingImports: ["dashboard"], machineKeys: [.unavailable, .approvalNeeded],
                                                   providerKeyReadsKnown: false, refusedProviders: ["DeepSeek", "OpenRouter"])
    acaExpect(combined.summary.contains("could not be read") && combined.summary.contains("approval")
              && combined.summary.contains("dashboard") && combined.summary.contains("OpenRouter")
              && combined.humanStep?.contains("Retry saved key") == true
              && combined.humanStep?.contains("Retry next to Saved key") == true
              && combined.humanStep?.contains("reopen") == true,
              "a machine read error must not hide another denial, a provider failure or a pending import")
    let known = AppControlDoctor.keychainCheck(pendingImports: [], machineKeys: [.missing, .ready], providerKeyReadsKnown: true)
    acaExpect(known.status == "ok" && known.summary == "No Keychain approval is waiting.",
              "nothing pending, and every provider key read known: ok")
    // F6-5: "nothing is waiting" only when that is known. A provider key
    // saved but not read yet in this run may be waiting for an approval that
    // only a Keychain read would show.
    let unknown = AppControlDoctor.keychainCheck(pendingImports: [], machineKeys: [], providerKeyReadsKnown: false)
    acaExpect(unknown.status == "unknown" && !unknown.summary.contains("No Keychain approval is waiting")
              && unknown.summary.hasPrefix("Unknown") && unknown.summary.contains("without reading the Keychain")
              && unknown.humanStep?.contains("Keychain Access") == true
              && unknown.humanStep?.contains("Retry next to Saved key") == true,
              "otherwise the Keychain area says it cannot tell, and names the click: \(unknown.summary)")
    let keys = AppControlDoctor.keysCheck(KeyCounts(dashboard: 1, peer: 0, requireKeyOnThisMac: true), recoveryNote: nil)
    acaExpect(keys.status == "warning" && keys.humanStep?.contains("--scope peer") == true,
              "require-key with a scope that has no key is a warning with the fix")
    acaExpect(AppControlDoctor.keysCheck(KeyCounts(dashboard: 0, peer: 0, requireKeyOnThisMac: false),
                                         recoveryNote: "The key file was unreadable.").status == "action_needed",
              "a recovered key file needs the person")
    let listeners = AppControlDoctor.listenerChecks([
        ListenerStatus(name: "otherMac", enabled: false, port: 1, running: false, loopbackAddresses: [], networks: [],
                       acceptedKeys: 0, failure: nil),
        ListenerStatus(name: "blobWorld", enabled: true, port: 7777, running: false, loopbackAddresses: [], networks: [],
                       acceptedKeys: nil, failure: "Port in use."),
    ])
    acaExpect(listeners.map(\.status) == ["ok", "action_needed"] && listeners.allSatisfy { $0.area == "listeners" },
              "listener checks say which listener needs a person")
    let local = AppControlDoctor.localNetworkCheck
    acaExpect(local.area == "local_network" && local.status == "unknown" && local.humanStep?.contains("Local Network") == true,
              "the local-network approval is stated, not guessed")
    let areas = Set(VisualizerDoctor.appAreas + ["local_network"])
    acaExpect(areas.isSubset(of: Set(DoctorCheck.areas)), "the app's areas are documented doctor areas")
    let router = acaSource(acaServices + "AppControlRouter.swift")
    let doctor = acaSection(router, from: "private func doctor()", to: "private func notificationPermission()")
    acaExpect(doctor.contains("AppControlDoctor.listenerChecks(") && doctor.contains("AppControlDoctor.keysCheck(")
              && doctor.contains("AppControlDoctor.notificationsCheck(") && doctor.contains("AppControlDoctor.keychainCheck(")
              && doctor.contains("services.legacyMigrationPending") && doctor.contains("AppControlDoctor.localNetworkCheck"),
              "the app answers every app area")
    acaExpect(doctor.contains("[services.peerTokenReadStatus] + peers.additional.map(")
              && !doctor.contains("retrySaved") && !doctor.contains("refreshPeerToken"),
              "doctor considers every saved machine key without asking Keychain again")
    acaExpect(router.contains("notificationSettings()") && !router.contains("requestAuthorization"),
              "doctor reads the notification permission and never prompts")
    acaExpect(doctor.contains("deepSeek.credentialState == .missing || deepSeek.observation != nil")
              && doctor.contains("openRouter.credentialState == .missing || openRouter.credits != nil")
              && doctor.contains("providerKeyReadsKnown: providerKeyReadsKnown"),
              "the Keychain area is known only when no saved provider key is still unread in this run")
}

private func testAppMoneyAndArguments() {
    acaExpect(AppControlMoney.micros(fromUSD: "12.50") == 12_500_000 && AppControlMoney.micros(fromUSD: "25") == 25_000_000
              && AppControlMoney.micros(fromUSD: "1.5") == 1_500_000 && AppControlMoney.micros(fromUSD: " 0.01 ") == 10_000,
              "dollar amounts become micro-dollars exactly")
    for bad in ["1.234", "-1", "abc", "", "1e3", "12.", ".5"] {
        acaExpect(AppControlMoney.micros(fromUSD: bad) == nil, "\(bad) is not a dollar amount")
    }
    acaExpect(AppControlMoney.usd(micros: 12_345_678) == "12.35" && AppControlMoney.usd(micros: 0) == "0.00"
              && AppControlMoney.usd(micros: 1_000_000_000_000) == "1000000.00"
              && AppControlMoney.usd(micros: -2_500_000) == "-2.50",
              "micro-dollars print as whole cents")
    acaExpect(AppControlMoney.usd(fromDisplay: "$1,234.50") == "1234.50" && AppControlMoney.usd(fromDisplay: "about $3") == nil,
              "Settings' spend text becomes a decimal string, or nothing")
    acaExpect(AppControlMoney.decimalText(Decimal(string: "7.88")!) == "7.88", "decimals keep their digits")

    acaExpect(AppControlArgs.flag(["all": true], "all") && !AppControlArgs.flag(["all": "true"], "all")
              && !AppControlArgs.flag(["all": 1], "all") && !AppControlArgs.flag([:], "all"),
              "a flag is only a real JSON true")
    acaExpect(AppControlArgs.strings(["scope": ["dashboard", "peer"]], "scope") == ["dashboard", "peer"]
              && AppControlArgs.strings(["scope": "peer"], "scope") == ["peer"],
              "a repeatable option reads as a list")
    if case .success(let value) = AppControlArgs.count([:], "weeks", fallback: 8, maximum: 104) {
        acaExpect(value == 8, "an absent count takes its default")
    }
    if case .success(let value) = AppControlArgs.count(["weeks": "500"], "weeks", fallback: 8, maximum: 104) {
        acaExpect(value == 104, "a count is capped")
    }
    if case .failure(let failure) = AppControlArgs.count(["limit": "0"], "limit", fallback: 50, maximum: 500) {
        acaExpect(failure.exit == .usage, "zero is a usage error")
    } else {
        acaExpect(false, "zero is refused")
    }
    acaExpect(AppControlGate.unknownCommand("x").exit == .usage, "an unknown command is a usage error")
}

private func testAppBackupsListAndStagingFolders() {
    acaWithTempRoot { root in
        let fm = FileManager.default
        let backups = root.appendingPathComponent("backups", isDirectory: true)
        try? fm.createDirectory(at: backups, withIntermediateDirectories: true)
        acaExpect(AppControlBackups.list(at: root.appendingPathComponent("missing")).isEmpty, "no backups folder lists nothing")
        let older = backups.appendingPathComponent("usage-2026-09-01-000000-aaaaaaaa", isDirectory: true)
        let newer = backups.appendingPathComponent("usage-2026-10-01-000000-bbbbbbbb", isDirectory: true)
        for (folder, created) in [(older, Date(timeIntervalSince1970: 1_780_000_000)),
                                  (newer, Date(timeIntervalSince1970: 1_790_000_000))] {
            try? fm.createDirectory(at: folder.appendingPathComponent("weekly-reports"), withIntermediateDirectories: true)
            try? Data(repeating: 1, count: 100).write(to: folder.appendingPathComponent("weekly-stats.json"))
            try? Data(repeating: 2, count: 20).write(to: folder.appendingPathComponent("weekly-reports/2026-W40.json"))
            try? fm.setAttributes([.creationDate: created], ofItemAtPath: folder.path)
        }
        try? fm.createDirectory(at: backups.appendingPathComponent(".pending-x"), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: backups.appendingPathComponent("usage-link"), withDestinationURL: older)
        let rows = AppControlBackups.list(at: root)
        acaExpect(rows.map(\.id) == [newer.lastPathComponent, older.lastPathComponent],
                  "backups list newest first, without pending folders or links")
        acaExpect(rows.allSatisfy { $0.sizeBytes == 120 && $0.createdAt != nil }, "each backup states its size and date")

        // Export staging: private, named, inside the root.
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        guard let export = try? AppControlStaging.makeExportFolder(in: staging) else {
            acaExpect(false, "an export folder can be made")
            return
        }
        var info = stat()
        acaExpect(export.lastPathComponent.hasPrefix(BackupStagedResult.stagingPrefix)
                  && lstat(export.path, &info) == 0 && info.st_mode & 0o777 == 0o700,
                  "the export folder is private and named for the CLI to find")
        acaExpect(AppControlStaging.isStagingFolder(export, prefix: BackupStagedResult.stagingPrefix, stagingRoot: staging)
                  && !AppControlStaging.isStagingFolder(export, prefix: BackupImportResult.stagingPrefix, stagingRoot: staging),
                  "an export folder is never taken for an import folder")
        acaExpect(AppControlStaging.staleExportFolders(in: staging, now: Date()).isEmpty,
                  "a fresh export is left for the CLI")
        acaExpect(AppControlStaging.staleExportFolders(in: staging, now: Date().addingTimeInterval(2 * 3600)) == [export]
                  && AppControlStaging.removeStaleExportFolders(in: staging, now: Date().addingTimeInterval(2 * 3600)) == 1
                  && !fm.fileExists(atPath: export.path),
                  "an export the CLI never collected is deleted after an hour")
        let lookalike = staging.appendingPathComponent("visualizer-export-not-a-uuid", isDirectory: true)
        try? fm.createDirectory(at: lookalike, withIntermediateDirectories: true)
        acaExpect(AppControlStaging.removeStaleExportFolders(in: staging, now: Date().addingTimeInterval(2 * 3600)) == 0
                  && fm.fileExists(atPath: lookalike.path),
                  "nothing but the app's own export folders is ever deleted")

        // Import staging: only a regular file the CLI copied in.
        let importFolder = staging.appendingPathComponent(BackupImportResult.stagingPrefix + UUID().uuidString, isDirectory: true)
        _ = mkdir(importFolder.path, 0o700)
        _ = chmod(importFolder.path, 0o700)
        let backupFile = importFolder.appendingPathComponent("usage.visualizerbackup")
        try? Data("backup".utf8).write(to: backupFile)
        acaExpect(AppControlStaging.importFile(backupFile.path, stagingRoot: staging)?.path == backupFile.standardizedFileURL.path,
                  "a file the CLI staged is accepted")
        acaExpect(AppControlStaging.importFile("usage.visualizerbackup", stagingRoot: staging) == nil
                  && AppControlStaging.importFile(importFolder.path + "/../" + importFolder.lastPathComponent + "/usage.visualizerbackup",
                                                  stagingRoot: staging) == nil,
                  "relative and climbing paths are refused")
        let elsewhere = root.appendingPathComponent("usage.visualizerbackup")
        try? Data("backup".utf8).write(to: elsewhere)
        acaExpect(AppControlStaging.importFile(elsewhere.path, stagingRoot: staging) == nil,
                  "a file outside an import folder is refused")
        let link = importFolder.appendingPathComponent("link.visualizerbackup")
        try? fm.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        acaExpect(AppControlStaging.importFile(link.path, stagingRoot: staging) == nil, "a link is refused")
        let hardLink = importFolder.appendingPathComponent("hard.visualizerbackup")
        _ = Darwin.link(elsewhere.path, hardLink.path)
        acaExpect(AppControlStaging.importFile(hardLink.path, stagingRoot: staging) == nil, "a hard-linked file is refused")
        _ = chmod(importFolder.path, 0o755)
        acaExpect(AppControlStaging.importFile(backupFile.path, stagingRoot: staging) == nil,
                  "a folder others can read is not a staging folder")
        _ = chmod(importFolder.path, 0o700)
        let exportNamed = try? AppControlStaging.makeExportFolder(in: staging)
        if let exportNamed {
            let wrongKind = exportNamed.appendingPathComponent("usage.visualizerbackup")
            try? Data("backup".utf8).write(to: wrongKind)
            acaExpect(AppControlStaging.importFile(wrongKind.path, stagingRoot: staging) == nil,
                      "the app never imports from its own export folder")
        }
        acaExpect(AppControlStaging.importFile(backupFile.path, stagingRoot: root) == nil,
                  "an import folder counts only directly inside the staging root")
    }
}

/// `sessions --other-mac` counts every live session the other Mac shares (the
/// pane's 24-row display cap does not apply), includes its ended ones with
/// --all, and says so when the other Mac's own export may have cut its numbers.
private func testAppOtherMacSessionsAreCountedInFull() {
    func session(_ index: Int, status: String = "working", agents: Int = 0) -> String {
        let children = (0..<agents).map { #"{"id":"c\#(index)-\#($0)","status":"working"}"# }.joined(separator: ",")
        return #"{"id":"peer-\#(index)","provider":"claude","displayName":"p\#(index)","status":"\#(status)","children":[\#(children)],"timestamps":{"startedAt":"2026-10-03T08:00:00Z"}}"#
    }
    func decode(_ sessions: [String]) -> PeerState? {
        try? PeerState.decode(acaJSON(#"{"schemaVersion":2,"machineName":"Laptop","sessions":["# + sessions.joined(separator: ",") + "]}"))
    }
    // #138: both CLI spellings reach this check (parser -> request -> router).
    let routerSource = acaSource(acaServices + "AppControlRouter.swift")
    acaExpect(routerSource.contains("if AppControlArgs.includesOtherMachines(args) {")
              && !routerSource.contains("AppControlArgs.flag(args, \"other-mac\")"),
              "sessions reads the other-machines option through the shared check, not one key")
    for spelling in ["--other-mac", "--other-machines"] {
        if case .run(let parsed) = VisualizerCLIParser.parse(["sessions", spelling]) {
            acaExpect(AppControlArgs.includesOtherMachines(parsed.requestArgs), "sessions \(spelling) asks for the other machines' rows")
        } else {
            acaExpect(false, "sessions \(spelling) parses")
        }
    }
    let thirty = (0..<30).map { session($0) } + [session(99, status: "dead")]
    guard let state = decode(thirty) else { acaExpect(false, "a 31-session peer export decodes"); return }
    let live = AppControlSessions.peerSessionsForCLI(state.sessions, includeEnded: false)
    acaExpect(PeerRules.visibleSessions(state.sessions).count == DomainTiming.Peer.displayCap
              && live.count == 30, "the CLI takes all 30 live sessions, past the pane's display cap (got \(live.count))")
    let rows = AppControlSessions.peerRows(live, machine: "Laptop", includeEnded: false)
    acaExpect(AppControlSessions.counts(rows).total == 30, "the other Mac's 30 sessions are all counted")
    acaExpect(AppControlSessions.peerSessionsForCLI(state.sessions, includeEnded: true).count == 31,
              "--all adds the other Mac's ended session")
    acaExpect(AppControlSessions.peerCapNote(state.sessions) == nil, "30 sessions without a big fan-out needs no note")

    let budget = (0..<DomainTiming.Peer.publishedSessionBudget).map { session($0) }
    if let full = decode(budget), let note = AppControlSessions.peerCapNote(full.sessions) {
        acaExpect(note.contains("\(DomainTiming.Peer.publishedSessionBudget)") && note.contains("may be higher"),
                  "a peer list at the export budget says its numbers may be higher")
    } else {
        acaExpect(false, "a peer list at the export budget gets a note")
    }
    if let fanOut = decode([session(1, agents: BlobWorldLiveBudget.limit)]) {
        acaExpect(AppControlSessions.peerCapNote(fanOut.sessions) != nil,
                  "a peer session at the per-session agent cap gets a note")
    } else {
        acaExpect(false, "a big peer fan-out decodes")
    }
}

/// When this copy cannot use the key list (another copy owns it, or it is not
/// private), nothing tells anyone to create keys — that would fail too; a
/// refused provider Keychain read is named with the step that asks again; and
/// a network volume without flock keeps the pre-lock behaviour.
private func testAppUnusableKeyListAndRefusedKeychainSayWhatToDo() {
    let counts = KeyCounts(dashboard: 0, peer: 0, requireKeyOnThisMac: true)
    let owned = AppControlDoctor.keysCheck(counts, recoveryNote: AccessKeyStore.anotherOwnerNote, storeAvailable: false)
    acaExpect(owned.status == "action_needed" && (owned.humanStep ?? "").contains("Quit the other copy")
              && !(owned.humanStep ?? "").contains("keys create"),
              "another copy owns the list: quit it and reopen, never create keys here")
    let notPrivate = AppControlDoctor.keysCheck(counts, recoveryNote: "The key list is not a private file; no key is accepted.",
                                                storeAvailable: false)
    acaExpect((notPrivate.humanStep ?? "").contains("private") && !(notPrivate.humanStep ?? "").contains("keys create"),
              "a list that is not private: make it private and reopen, never create keys here")
    let setAside = AppControlDoctor.keysCheck(counts, recoveryNote: "The key list could not be read and was set aside.",
                                              storeAvailable: true)
    acaExpect((setAside.humanStep ?? "").contains("keys create"), "a list that was set aside: create new keys")
    acaExpect(AppControlListeners.requireKeyWarnings(missing: AccessKeyScope.allCases, storeAvailable: false)
              == [AppControlListeners.keyStoreUnusableWarning],
              "require-key in a copy that cannot use the list says so instead of asking for keys")
    acaExpect(AppControlListeners.requireKeyWarnings(missing: [.peer]).count == 1, "the usable case is unchanged")
    let refused = AppControlDoctor.keychainCheck(pendingImports: [], machineKeys: [], providerKeyReadsKnown: false,
                                                 refusedProviders: ["DeepSeek"])
    acaExpect(refused.status == "action_needed" && refused.summary.contains("DeepSeek")
              && refused.humanStep?.contains("Retry next to Saved key") == true
              && refused.humanStep?.contains("Always Allow") == false,
              "a refused balance read names the provider and its non-interactive retry")
    acaExpect(!VisualizerCLIRender.closedReason("key_store_unavailable").contains("could not be read")
              && VisualizerCLIRender.closedReason("key_store_unavailable").contains("another copy"),
              "the closed reason names the real causes")
    let keys = acaSource("Sources/ClaudeVisualizerCore/AccessKeys.swift")
    acaExpect(keys.contains("if errno == ENOTSUP || errno == EOPNOTSUPP || errno == ENOLCK { return .owned(descriptor) }"),
              "a home folder without flock keeps owning the list")
    let router = acaSource(acaServices + "AppControlRouter.swift")
    acaExpect(router.contains("storeAvailable: services.accessKeys.isAvailable") && router.contains("refusedProviders: refused"),
              "doctor passes the store state and the refused providers")
}
