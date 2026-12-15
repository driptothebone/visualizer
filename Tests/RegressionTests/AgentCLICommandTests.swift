import CoreFoundation
import Darwin
import Foundation
import ClaudeVisualizerCore

// agent-cli lane — the `visualizer` CLI (SPEC sections 4 and 7).
//
// The CLI runs in-process through `VisualizerCLI.run` with an injected
// context (no terminal, no real app, no `open`), against a real ControlServer
// on a private temp socket whose router answers the canonical typed results
// below. JSON envelopes are pinned as fixtures in
// Tests/RegressionTests/Fixtures/agent-cli/envelopes/; run with
// VISUALIZER_AGENT_CLI_RECORD=1 to re-record them after an intended change.

private func acmExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: [agent-cli command] \(message)\n", stderr)
        exit(1)
    }
}

private let acmRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let acmFixtureFolder = acmRepositoryRoot.appendingPathComponent("Tests/RegressionTests/Fixtures/agent-cli/envelopes")
private let acmRecording = ProcessInfo.processInfo.environment["VISUALIZER_AGENT_CLI_RECORD"] == "1"
private let acmT0 = Date(timeIntervalSince1970: 1_790_000_000)
private let acmSecret = "vz-k7mq2x-9tdr4h-a3wn8e-p5vc6j"

private func acmSource(_ relative: String) -> String {
    (try? sourceText(contentsOf: acmRepositoryRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private func acmJSON(_ text: String) -> [String: Any]? {
    guard let data = text.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

// MARK: - Canonical answers

private enum ACMCanonical {
    static let appInfo = AppInfo(version: "1.3.48", build: "126", bundleIdentifier: VisualizerLaunchTarget.bundleIdentifier)

    static func listener(_ name: String, port: Int, enabled: Bool = true, tailscaleReason: String? = "no_key",
                         keys: Int? = 0) -> ListenerStatus {
        ListenerStatus(name: name, enabled: enabled, port: port, running: enabled, loopbackAddresses: ["127.0.0.1"],
                       networks: [NetworkReach(network: "lan", wanted: false, open: false, addresses: [], closedReason: nil),
                                  NetworkReach(network: "tailscale", wanted: true, open: tailscaleReason == nil,
                                               addresses: tailscaleReason == nil ? ["100.101.102.103"] : [],
                                               closedReason: tailscaleReason)],
                       acceptedKeys: keys, failure: nil)
    }

    static var listeners: [ListenerStatus] {
        [listener("dashboard", port: 8077),
         listener("otherMac", port: 8078, tailscaleReason: nil, keys: 1),
         ListenerStatus(name: "blobWorld", enabled: false, port: 7777, running: false, loopbackAddresses: [],
                        networks: [], acceptedKeys: nil, failure: nil)]
    }

    static let phone = KeyRow(name: "phone", scopes: ["dashboard"], state: "active", createdAt: acmT0, expiresAt: nil,
                              revokedAt: nil, lastUsedAt: acmT0.addingTimeInterval(60), lastNetwork: "tailscale",
                              lastListener: "dashboard", origin: "generated")
    static let legacy = KeyRow(name: AccessKeyStore.legacyPeerKeyName, scopes: ["peer"], state: "active", createdAt: acmT0,
                               expiresAt: nil, revokedAt: nil, lastUsedAt: nil, lastNetwork: nil, lastListener: nil,
                               origin: "legacy")

    static func provider(_ id: String, connected: Bool) -> ProviderRow {
        switch id {
        case "deepseek":
            return ProviderRow(id: id, name: "DeepSeek", connected: connected, kind: "balance",
                               balance: connected ? [CLIAmount(currency: "USD", total: "12.34")] : nil, limitsSummary: nil,
                               lastCheckedAt: connected ? acmT0 : nil, error: nil, signInCommand: nil)
        case "nous":
            return ProviderRow(id: id, name: "Nous Portal", connected: false, kind: "balance", balance: nil, limitsSummary: nil,
                               lastCheckedAt: nil, error: nil,
                               signInCommand: "Sign in from visualizer: Settings › Providers › Nous Portal.",
                               signIn: ProviderSignInStatus.signedOut.rawValue)
        case "glm":
            return ProviderRow(id: id, name: "GLM", connected: true, kind: "limits", balance: nil,
                               limitsSummary: "5-hour 12% · weekly 30%", lastCheckedAt: acmT0, error: nil, signInCommand: nil)
        default:
            return ProviderRow(id: id, name: "OpenRouter", connected: connected, kind: "balance", balance: nil,
                               limitsSummary: nil, lastCheckedAt: nil, error: nil, signInCommand: nil)
        }
    }

    static func settingRow(_ id: String, _ value: SettingValue?) -> SettingRow {
        SettingRow(spec: SettingsCatalog.spec(id)!, value: value)
    }

    static let backupID = "2026-09-21T18-13-20Z"

    /// The typed answer for every routed command, as the app's router would
    /// build it. `backups.create` is staged by the router itself.
    static func result(for command: String) -> (json: [String: Any], partial: Bool)? {
        switch command {
        case "status":
            return (StatusResult(app: appInfo, sessions: SessionCounts(working: 2, available: 1, total: 3),
                                 sessionsUnavailableReason: nil,
                                 limits: [LimitRow(provider: "claude", window: "five_hour", usedPercent: 42,
                                                   resetsAt: acmT0.addingTimeInterval(3600), freshness: "fresh", observedAt: acmT0)],
                                 balances: [BalanceRow(provider: "deepseek", amounts: [CLIAmount(currency: "USD", total: "12.34")],
                                                       observedAt: acmT0)],
                                 listeners: listeners, keys: KeyCounts(dashboard: 1, peer: 1, requireKeyOnThisMac: false),
                                 usage: StatusUsage(today: UsageSummary(totalTokens: 1_234_567, moneyUSDByKind: ["estimated_api": "1.23"], partial: false),
                                                    last7Days: UsageSummary(totalTokens: 9_876_543, moneyUSDByKind: ["estimated_api": "9.87", "actual_api": "0.50"], partial: false),
                                                    unavailableReason: nil),
                                 alerts: [OverviewAlert(severity: "critical", project: "visualizer", provider: "claude",
                                                        message: "Context 92% full (250K)"),
                                          OverviewAlert(severity: "warning", project: nil, provider: "codex",
                                                        message: "5-hour limit at 85%")],
                                 recentEvents: [OverviewEvent(time: acmT0, kind: "finished", provider: "claude",
                                                              project: "visualizer", message: "finished and ready"),
                                                OverviewEvent(time: acmT0.addingTimeInterval(-600), kind: "accomplished",
                                                              provider: "codex", project: "website", message: "goal accomplished")]).json, false)
        case "sessions.list":
            return (SessionsResult(observedAt: acmT0, counts: SessionCounts(working: 1, available: 1, total: 2), sessions: [
                SessionRow(id: "a1b2c3d4", machine: "this-mac", harness: "claude", project: "visualizer", state: "working",
                           agents: 2, contextPercent: 37.5, model: "Fable 5", startedAt: acmT0.addingTimeInterval(-3600),
                           lastActiveAt: acmT0),
                SessionRow(id: "e5f6a7b8", machine: "studio", harness: "codex", project: "website", state: "available",
                           agents: 0, contextPercent: nil, model: nil, startedAt: nil, lastActiveAt: nil),
            ], unavailableReason: nil).json, false)
        case "usage":
            return (QueryDocumentResult(document: ["outcome": "ok", "groups": [["model": "Fable 5", "totalTokens": 1200]],
                                                   "generatedAt": "2026-09-21T18:13:20Z"]).json, false)
        case "series":
            let document: [String: Any] = ["outcome": "partial", "points": [["key": "2026-09-21", "totalTokens": 900]],
                                           "coverage": ["state": "partial", "reason": "one source has no data yet"]]
            return (QueryDocumentResult(document: document).json, true)
        case "pricing":
            return (QueryDocumentResult(document: ["outcome": "empty", "flags": [Any]()]).json, false)
        case "reports.list":
            return (QueryDocumentResult(document: ["outcome": "ok", "reports": [["token": "tok_example", "title": "Week 39"]]]).json, false)
        case "reports.show":
            return (QueryDocumentResult(document: ["outcome": "ok", "report": ["title": "Week 39", "totalTokens": 5000]]).json, false)
        case "limits":
            return (LimitsResult(limits: [
                LimitRow(provider: "claude", window: "five_hour", usedPercent: 42, resetsAt: acmT0.addingTimeInterval(3600),
                         freshness: "fresh", observedAt: acmT0),
                LimitRow(provider: "codex", window: "weekly", usedPercent: nil, resetsAt: nil, freshness: "unavailable", observedAt: nil),
            ]).json, false)
        case "balances":
            return (BalancesResult(balances: [BalanceRow(provider: "deepseek", amounts: [CLIAmount(currency: "USD", total: "12.34")],
                                                         observedAt: acmT0)]).json, false)
        case "history":
            return (HistoryResult(weeks: [HistoryWeek(weekId: "2026-W39", weekStart: acmT0, tools: [
                HistoryToolRow(tool: "claude-code", tokens: 1_000_000, costUSD: "1.50", sessions: 3, activeSeconds: 5400),
                HistoryToolRow(tool: "codex-cli", tokens: nil, costUSD: nil, sessions: nil, activeSeconds: nil),
            ])], unavailableReason: nil).json, false)
        case "peer.status":
            return (PeerStatus(enabled: true, lanAddress: "", tailscaleAddress: "100.101.102.103", activeAddress: "100.101.102.103",
                               connection: "live", machineName: "studio", lastError: nil, usageSharing: "on",
                               outboundKeyStored: true, sharing: listener("otherMac", port: 8078, tailscaleReason: nil, keys: 1),
                               acceptedKeys: 1).json, false)
        case "access-log.list":
            return (AccessLogResult(events: [
                AccessLogEvent(time: acmT0, listener: "dashboard", network: "tailscale", client: "100.101.102.104", route: "page",
                               status: 200, count: 3, key: "phone", auth: "session"),
                AccessLogEvent(time: acmT0, listener: "peer", network: "lan", client: "192.168.1.20", route: "refused",
                               status: 403, count: 1, key: nil, auth: "wrong"),
            ]).json, false)
        case "access-log.clear":
            return (AccessLogClearResult(cleared: true).json, false)
        case "blob-world.status":
            return (BlobWorldStatus(enabled: true, running: true, port: 7777, url: "http://127.0.0.1:7777/", otherMacBlobs: true,
                                    hideIdle: true, hideNames: false, blobs: BlobCounts(working: 1, available: 1, idle: 0, total: 2),
                                    failure: nil).json, false)
        case "settings.list":
            return (SettingsListResult(settings: SettingsCatalog.all.filter { $0.page == "display" }.prefix(3)
                .map { SettingRow(spec: $0, value: $0.defaultValue) }).json, false)
        case "settings.get":
            return (SettingResult(setting: settingRow("display.theme", .string("retro"))).json, false)
        case "settings.set":
            return (SettingChangeResult(setting: settingRow("display.theme", .string("standard")), changed: true).json, false)
        case "settings.reset":
            return (SettingsResetResult(settings: [settingRow("display.theme", .string("retro"))], changed: ["display.theme"]).json, false)
        case "network.status":
            return (NetworkStatusResult(requireKeyOnThisMac: false, listeners: listeners).json, false)
        case "peer.address":
            return (PeerAddressResult(lanAddress: "", tailscaleAddress: "100.101.102.103", changed: true).json, false)
        case "peer.key.set":
            return (PeerKeyResult(stored: true, changed: true).json, false)
        case "peer.key.remove":
            return (PeerKeyResult(stored: false, changed: true).json, false)
        case "keys.list":
            return (KeysResult(keys: [phone, legacy], requireKeyOnThisMac: false, recoveryNote: nil).json, false)
        case "keys.create":
            return (KeyCreatedResult(key: phone, secret: acmSecret,
                                     dashboard: KeyCreatedDashboard(enabled: true,
                                                                    urls: [DashboardURL(network: "tailscale", url: "http://100.101.102.103:8077/login")],
                                                                    closedReasons: ["Local network: switched off."],
                                                                    nextSteps: ["Open the address on the phone and enter the secret once."]),
                                     peer: nil).json, false)
        case "keys.revoke":
            var revoked = phone
            revoked.state = "revoked"
            revoked.revokedAt = acmT0.addingTimeInterval(120)
            return (KeyChangeResult(key: revoked).json, false)
        case "keys.rename":
            var renamed = phone
            renamed.name = "tablet"
            return (KeyChangeResult(key: renamed).json, false)
        case "providers.directory":
            return (ProviderDirectoryResult(coverage: .available, observations: [
                .init(tool: .hermes, recordedBackend: "openrouter"),
                .init(tool: .opencode, recordedBackend: nil)
            ], accounts: ProviderDirectory.macAccounts(claude: .observed, codex: .unknown, glm: .disabled,
                kimi: .authenticationRequired, nous: .unknown, deepSeek: .stored, openRouter: .missing)).json, false)
        case "providers.list", "providers.refresh":
            return (ProvidersResult(providers: [provider("deepseek", connected: true), provider("openrouter", connected: false),
                                                provider("nous", connected: false), provider("glm", connected: true)]).json, false)
        case "providers.key.set":
            return (ProviderChangeResult(provider: provider("deepseek", connected: true), changed: true).json, false)
        case "providers.key.remove":
            return (ProviderChangeResult(provider: provider("deepseek", connected: false), changed: true).json, false)
        case "budgets.list":
            return (BudgetsResult(budgets: [BudgetRow(route: "openrouter", monthlyLimitUSD: "25.00", spentThisMonthUSD: "3.10")]).json, false)
        case "budgets.set":
            return (BudgetChangeResult(route: "openrouter",
                                       budget: BudgetRow(route: "openrouter", monthlyLimitUSD: "25.00", spentThisMonthUSD: "3.10"),
                                       changed: true).json, false)
        case "budgets.remove":
            return (BudgetChangeResult(route: "openrouter", budget: nil, changed: true).json, false)
        case "names.list":
            return (NamesResult(names: [NameRow(host: "http://lab-node.local:8000", name: "Lab node")]).json, false)
        case "names.set":
            return (NameChangeResult(host: "http://lab-node.local:8000", name: NameRow(host: "http://lab-node.local:8000", name: "Lab node"),
                                     changed: true).json, false)
        case "names.remove":
            return (NameChangeResult(host: "http://lab-node.local:8000", name: nil, changed: true).json, false)
        case "peer.machines.list":
            return (PeerMachinesResult(machines: acmMachines, changed: false).json, false)
        case "peer.machines.add", "peer.machines.set":
            return (PeerMachinesResult(machines: acmMachines, changed: true, machine: "m0123456789ab").json, false)
        case "peer.machines.remove":
            return (PeerMachinesResult(machines: [acmMachines[0]], changed: true, machine: "m0123456789ab").json, false)
        case "peer.key.retry":
            return (PeerKeyRetryResult(machine: nil, stored: true, readStatus: "ready", ready: true, problem: nil).json, false)
        case "display.reset":
            return (DisplayResetResult(changed: true).json, false)
        case "dashboard.open":
            return (DashboardOpenResult(opened: true, url: "http://127.0.0.1:8077/").json, false)
        case "names.models.list":
            return (ModelNamesResult(models: [acmModel]).json, false)
        case "names.models.set":
            return (ModelNameChangeResult(host: "lab-node.local", modelID: "default", model: acmModel, changed: true).json, false)
        case "names.models.remove":
            return (ModelNameChangeResult(host: "lab-node.local", modelID: "default", model: nil, changed: true).json, false)
        case "projects.group.create", "projects.group.rename", "projects.group.add", "projects.group.remove", "projects.group.delete", "projects.group.list":
            return (ProjectsResult(assignments: [:], profiles: [], projects: [], changed: true, groups: ["suite": ["visualizer"]]).json, false)
        case "profiles.list", "profiles.archive", "profiles.unarchive":
            return (ProfilesResult(profiles: [.init(name: "builder", archived: true, foundOnThisMac: false)], changed: true).json, false)
        case "projects.list":
            return (["assignments": ["beta": "gamma"], "profiles": ["beta", "alpha"], "projects": ["gamma", "visualizer"], "groups": [String: [String]](), "changed": false] as [String: Any], false)
        case "projects.assign":
            return (["assignments": ["beta": "gamma", "alpha": "visualizer"], "profiles": ["beta", "alpha"], "projects": ["gamma", "visualizer"], "groups": [String: [String]](), "changed": true] as [String: Any], false)
        case "projects.unassign":
            return (["assignments": [String: String](), "profiles": ["beta", "alpha"], "projects": ["gamma", "visualizer"], "groups": [String: [String]](), "changed": true] as [String: Any], false)
        case "backups.list":
            return (BackupsResult(backups: [BackupRow(id: backupID, createdAt: acmT0, sizeBytes: 1_048_576)]).json, false)
        case "backups.import":
            return (BackupImportResult(summary: ["importedDays": 12, "machine": "studio"], backup: backupID).json, false)
        case "backups.restore":
            return (BackupRestoreResult(restored: "2026-09-20T08-00-00Z", safetyBackup: backupID).json, false)
        case "history.clear":
            return (HistoryClearResult(cleared: true, backup: backupID).json, false)
        case "history.recheck":
            return (HistoryRecheckResult(checked: true, parts: 412, differingParts: 0, documentDiffered: false, published: true,
                                         reason: nil).json, false)
        case "app.quit":
            return (QuitResult(quitting: true).json, false)
        case "app.doctor":
            return (DoctorResult(checks: [
                DoctorCheck(id: "listeners.dashboard", area: "listeners", status: "warning",
                            summary: "The web dashboard is on, but Tailscale stays closed: create a key first.",
                            humanStep: AccessKeyHints.create(scope: "dashboard")),
                DoctorCheck(id: "keys.store", area: "keys", status: "ok", summary: "2 keys; the key file is private."),
                DoctorCheck(id: "notifications.permission", area: "notifications", status: "action_needed",
                            summary: "macOS has not allowed notifications from visualizer.",
                            humanStep: "Open System Settings › Notifications › visualizer and turn on Allow Notifications."),
                DoctorCheck(id: "keychain.migration", area: "keychain", status: "ok", summary: "Nothing is waiting for an approval."),
            ]).json, false)
        case "app.version":
            return (VersionResult(app: appInfo).json, false)
        case "cli.status":
            return (CommandLineToolResult(state: "linked", removedByUser: false, onPath: nil,
                                          message: "~/.local/bin/visualizer is linked to this copy of visualizer.").json, false)
        case "cli.install":
            return (CommandLineToolResult(state: "linked", removedByUser: false, onPath: nil, change: "linked",
                                          message: "Linked ~/.local/bin/visualizer.").json, false)
        case "cli.remove":
            return (CommandLineToolResult(state: "missing", removedByUser: true, onPath: nil, change: "removed",
                                          message: "Removed ~/.local/bin/visualizer. Reinstall brings it back.").json, false)
        default:
            return nil
        }
    }
}

// MARK: - Harness

/// Records what reached the app and answers canonically, or as overridden.
private final class ACMRouter: ControlRouter, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(command: String, args: [String: Any])] = []
    private var replies: [String: ControlReply] = [:]
    let stagingRoot: URL

    init(stagingRoot: URL) { self.stagingRoot = stagingRoot }

    var calls: [(command: String, args: [String: Any])] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    func override(_ command: String, _ reply: ControlReply?) {
        lock.lock(); replies[command] = reply; lock.unlock()
    }

    func reset() {
        lock.lock(); log.removeAll(); replies.removeAll(); lock.unlock()
    }

    private func record(_ command: String, _ args: [String: Any]) -> ControlReply? {
        lock.lock(); defer { lock.unlock() }
        log.append((command, args))
        return replies[command]
    }

    func handle(command: String, args: [String: Any]) async -> ControlReply {
        if let reply = record(command, args) { return reply }
        if command == "backups.create" { return stageBackup() }
        guard let canonical = ACMCanonical.result(for: command) else {
            return .failure(.usage("unknown_command", "no canonical answer"))
        }
        return .ok(canonical.json, partial: canonical.partial)
    }

    /// What the app does for `backups.create`: a private staging folder in
    /// the user's temp folder, holding the file.
    private func stageBackup() -> ControlReply {
        let folder = stagingRoot.appendingPathComponent(BackupStagedResult.stagingPrefix + UUID().uuidString)
        guard mkdir(folder.path, 0o700) == 0 else { return .failure(.failed("staging_failed", "mkdir")) }
        let file = folder.appendingPathComponent("visualizer-history-2026-09-21.\(UsageLedgerBackup.fileExtension)")
        guard FileManager.default.createFile(atPath: file.path, contents: Data("hello".utf8)) else {
            return .failure(.failed("staging_failed", "write"))
        }
        return .ok(BackupStagedResult(stagedPath: file.path, fileName: file.lastPathComponent, sizeBytes: 5).json)
    }
}

/// Everything a run records from its context.
private final class ACMRecorder {
    var prompts: [String] = []
    var hiddenPrompts: [String] = []
    var opened: [[String]] = []
    var transports = 0
}

private final class ACMHarness {
    let base: URL
    let staging: URL
    let workingFolder: URL
    let output: URL
    let socketURL: URL
    let router: ACMRouter
    let server: ControlServer

    init() {
        base = AgentCLITemporaryEntries.folder("commands")
        staging = base.appendingPathComponent("staging", isDirectory: true)
        workingFolder = base.appendingPathComponent("cwd", isDirectory: true)
        output = base.appendingPathComponent("out", isDirectory: true)
        for folder in [base, staging, workingFolder, output] {
            acmExpect(mkdir(folder.path, 0o700) == 0, "the harness folder \(folder.lastPathComponent) is created")
        }
        socketURL = base.appendingPathComponent(ControlChannel.socketFileName)
        router = ACMRouter(stagingRoot: staging)
        server = ControlServer(socketURL: socketURL, router: router)
        do {
            try server.start()
        } catch {
            acmExpect(false, "the harness server starts: \(error)")
        }
    }

    func close() {
        server.stop()
        try? FileManager.default.removeItem(at: base)
    }

    var missingSocket: String { base.appendingPathComponent("missing/\(ControlChannel.socketFileName)").path }

    func local(executable: String? = nil, recorder: ACMRecorder) -> VisualizerCLILocal {
        VisualizerCLILocal(
            executablePath: { executable },
            bundleInfo: VisualizerCLILocal.readBundleInfo,
            openApplication: { arguments in
                recorder.opened.append(arguments)
                return 0
            },
            sleep: { _ in },
            interfaceAddresses: { ["127.0.0.1", "192.168.1.10", "100.101.102.103"] },
            firewallEnabled: { false },
            isQuarantined: { _ in false },
            stagingRoot: staging,
            currentDirectory: workingFolder,
            homeDirectory: base
        )
    }

    func context(stdin: String? = nil, terminal: Bool = false, answer: String? = nil, hidden: String? = nil,
                 executable: String? = nil, recorder: ACMRecorder = ACMRecorder()) -> VisualizerCLIContext {
        VisualizerCLIContext(
            environment: ["PATH": "/usr/bin:/bin"],
            stdinIsTerminal: terminal,
            stdoutIsTerminal: terminal,
            readConfirmation: { answer },
            readHiddenSecret: { prompt in
                recorder.hiddenPrompts.append(prompt)
                return hidden
            },
            readStandardInput: { limit in
                let data = Data((stdin ?? "").utf8)
                return data.count <= limit ? data : nil
            },
            writePrompt: { recorder.prompts.append($0) },
            transport: { url, timeout in
                recorder.transports += 1
                return ControlClient(socketURL: url, responseTimeout: min(timeout, 20))
            },
            local: local(executable: executable, recorder: recorder),
            now: { acmT0.addingTimeInterval(300) },
            timeZone: TimeZone(identifier: "UTC")!
        )
    }

    /// Runs against this harness's server (`--socket` appended).
    func run(_ arguments: [String], context: VisualizerCLIContext? = nil) -> VisualizerCLIOutcome {
        VisualizerCLI.run(arguments + ["--socket", socketURL.path], context: context ?? self.context())
    }

    func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "/private" + base.path, with: "<tmp>")
            .replacingOccurrences(of: base.path, with: "<tmp>")
    }
}

/// Key paths and JSON types, so a renamed field or a number that became a
/// string fails with a readable difference.
private func acmShape(_ value: Any, _ path: String, _ shape: inout [String: String]) {
    func note(_ type: String) {
        if let existing = shape[path], existing != type {
            shape[path] = Set(existing.split(separator: "|").map(String.init) + [type]).sorted().joined(separator: "|")
        } else {
            shape[path] = type
        }
    }
    if value is NSNull {
        note("null")
    } else if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() {
        note("bool")
    } else if value is NSNumber {
        note("number")
    } else if value is String {
        note("string")
    } else if let list = value as? [Any] {
        note("array")
        for item in list { acmShape(item, path + "[]", &shape) }
    } else if let object = value as? [String: Any] {
        note("object")
        for (key, item) in object { acmShape(item, path + "." + key, &shape) }
    } else {
        note("unknown")
    }
}

private func acmShapeDifferences(expected: Any, actual: Any) -> [String] {
    var left: [String: String] = [:]
    var right: [String: String] = [:]
    acmShape(expected, "$", &left)
    acmShape(actual, "$", &right)
    var differences: [String] = []
    for key in Set(left.keys).union(right.keys).sorted() where left[key] != right[key] {
        differences.append("\(key): fixture \(left[key] ?? "absent"), now \(right[key] ?? "absent")")
    }
    return differences
}

private func acmPrettyJSON(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { return "" }
    return text + "\n"
}

/// Compares (or, when recording, writes) one envelope fixture.
private func acmCheckFixture(_ name: String, _ envelope: [String: Any]) {
    let url = acmFixtureFolder.appendingPathComponent(name + ".json")
    if acmRecording {
        try? FileManager.default.createDirectory(at: acmFixtureFolder, withIntermediateDirectories: true)
        acmExpect((try? acmPrettyJSON(envelope).write(to: url, atomically: true, encoding: .utf8)) != nil, "fixture \(name) is written")
        return
    }
    guard let text = try? sourceText(contentsOf: url, encoding: .utf8), let fixture = acmJSON(text) else {
        acmExpect(false, "fixture \(name).json exists (record with VISUALIZER_AGENT_CLI_RECORD=1)")
        return
    }
    let differences = acmShapeDifferences(expected: fixture, actual: envelope)
    acmExpect(differences.isEmpty, "\(name): the JSON schema drifted from its fixture:\n  " + differences.joined(separator: "\n  "))
    acmExpect(NSDictionary(dictionary: fixture).isEqual(to: envelope),
              "\(name): the envelope differs from its fixture.\nfixture:\n\(text)\nnow:\n\(acmPrettyJSON(envelope))")
}

// MARK: - Checks

func runAgentCLICommandTests() {
    testCLICommandsDocumentCarriesTheSecretHandling()
    testCLIPrivatePathsStayLocal()
    testCLIEveryCommandParses()
    testCLIParserEdges()
    testCLIHelpWorksEverywhereWithoutTheApp()
    testCLITypedResultsRoundTripAndRefuseDrift()
    testCLIEnvelopeSnapshotsForEveryRoutedCommand()
    testCLIExitCodesForEveryFailureKind()
    testCLIDestructiveCommandsNeedConfirmation()
    testCLISecretsComeFromStandardInputOnly()
    testCLISettingsListAndDoctorWithoutTheApp()
    testCLILegacyDispatch()
    testCLIVersionAndLaunch()
    testCLIBackupTransferIsSafe()
    testCLISourceStaysOffAppStorage()
    testCLIQueriesReachTheAppExactly()
    testCLINeverEchoesASecretItRefuses()
    testCLIImportCopiesBytesNeverLinks()
    testCLIImportRemovesStaleCopies()
    testCLILaunchWaitKeepsOneDeadline()
    testCLIDoctorAlwaysReportsEveryArea()
    testCLIKeysCreateHintsKeepTheSecretInAPrivateFile()
    testCLIDoctorFirewallAndProviderRefreshWords()
}

/// R12 (wave 4) and W5-2 (wave 5): `keys create` prints its secret, so an
/// agent that follows the CLI's own hints — not docs/AGENT-SETUP.md — would
/// get the secret in its transcript. Every hint that suggests `keys create`
/// renders through ONE Core helper (`AccessKeyHints`) and gives ONLY the
/// private-file form: in the home folder (an agent's current folder is
/// usually a git checkout), never over an existing file (`set -C`), with
/// the sentence that the person, not the agent, opens it. Wave 4 had two
/// helpers that wrote `> key.txt` in the current folder, and bare
/// `keys create NAME` hints beside them.
private func testCLIKeysCreateHintsKeepTheSecretInAPrivateFile() {
    // The one form, exactly as docs/AGENT-SETUP.md writes it (plus `set -C`).
    acmExpect(AccessKeyHints.privateFileCommand(scope: "dashboard")
              == #"(umask 077 && set -C && visualizer keys create NAME --scope dashboard --yes > "$HOME/visualizer-NAME-key.txt")"#,
              "the private-file form: \(AccessKeyHints.privateFileCommand(scope: "dashboard"))")
    acmExpect(AccessKeyHints.secretSentence == "The secret is printed once, into that file only. "
              + "Do not print or read the file yourself: the person opens it, uses the key, then deletes it.",
              "and its sentence")
    acmExpect(AccessKeyHints.create(scope: "peer")
              == "Create one with: " + AccessKeyHints.privateFileCommand(scope: "peer") + ". " + AccessKeyHints.secretSentence,
              "a whole hint is the lead, the form and the sentence")

    guard let spec = VisualizerCommands.all.first(where: { $0.id == "keys.create" }) else {
        acmExpect(false, "keys create is in the command table")
        return
    }
    let help = VisualizerCLIRender.helpText(.command(spec))
    acmExpect(help.contains("printed once") && help.contains(AccessKeyHints.privateFileCommand(scope: "SCOPE"))
              && help.contains(AccessKeyHints.secretSentence),
              "keys create --help says the secret is printed once and gives the private-file form:\n\(help)")

    let style = VisualizerCLIRender.Style(now: Date(timeIntervalSince1970: 1_790_000_000),
                                          timeZone: TimeZone(identifier: "America/New_York")!)
    let empty = VisualizerCLIRender.human(commandID: "keys.list",
        result: KeysResult(keys: [], requireKeyOnThisMac: false, recoveryNote: nil).json, style: style) ?? ""
    acmExpect(empty.contains(AccessKeyHints.create(scope: "dashboard")),
              "an empty key list suggests keys create in the private-file form:\n\(empty)")
    acmExpect(acmBareKeysCreate(empty).isEmpty, "and never the bare command: \(acmBareKeysCreate(empty))")

    func closed(_ name: String) -> ListenerStatus {
        ListenerStatus(name: name, enabled: true, port: 28_077, running: true, loopbackAddresses: ["127.0.0.1", "::1"],
                       networks: [NetworkReach(network: "lan", wanted: true, open: false, addresses: [], closedReason: "no_key"),
                                  NetworkReach(network: "tailscale", wanted: true, open: false, addresses: [],
                                               closedReason: "no_key")],
                       acceptedKeys: 0, failure: nil)
    }
    let network = VisualizerCLIRender.human(commandID: "network.status",
        result: NetworkStatusResult(requireKeyOnThisMac: false, listeners: [closed("dashboard"), closed("otherMac")]).json,
        style: style) ?? ""
    for scope in ["dashboard", "peer"] {
        acmExpect(network.contains(AccessKeyHints.create(scope: scope)),
                  "a network closed for want of a \(scope) key gives the private-file form:\n\(network)")
        acmExpect(network.components(separatedBy: AccessKeyHints.privateFileCommand(scope: scope)).count - 1 == 1,
                  "once per listener, not once per network")
    }
    acmExpect(acmBareKeysCreate(network).isEmpty,
              "no closed network names the bare command beside it: \(acmBareKeysCreate(network))")

    // The status line and a setting change's listeners render the same way.
    let change = VisualizerCLIRender.human(commandID: "settings.set",
        result: SettingChangeResult(setting: SettingRow(spec: SettingsCatalog.spec("network.dashboard.tailscale")!, value: .bool(true)),
                                    changed: true, warnings: [], listeners: [closed("dashboard")]).json,
        style: style) ?? ""
    acmExpect(change.contains(AccessKeyHints.create(scope: "dashboard")) && acmBareKeysCreate(change).isEmpty,
              "turning a network on without a key gives the private-file form only:\n\(change)")
}

/// Every `keys create` in `text` that is not inside the private-file form
/// (for any scope a hint uses): what an agent could run with the secret
/// landing in its own output.
func acmBareKeysCreate(_ text: String) -> [String] {
    var rest = text
    for scope in ["dashboard", "peer", "api-read", "SCOPE"] {
        rest = rest.replacingOccurrences(of: AccessKeyHints.privateFileCommand(scope: scope), with: "")
    }
    return rest.components(separatedBy: "\n").filter { $0.contains("keys create") }
}

/// A sample value for each argument name in the command table.
private func acmSample(_ argument: CLIArgumentSpec, of spec: CLICommandSpec) -> String {
    if let choices = argument.choices { return choices[0] }
    switch argument.name {
    case "id": return "display.theme"
    case "value": return "standard"
    case "token": return "tok_example"
    case "name": return "phone"
    case "old": return "phone"
    case "new": return "tablet"
    case "route": return "openrouter"
    case "usd": return "25"
    case "host": return "http://lab-node.local:8000"
    case "file": return "history.visualizerbackup"
    default: return "x"
    }
}

private func acmMinimalArguments(_ spec: CLICommandSpec) -> [String] {
    var arguments = spec.words
    for argument in spec.arguments where argument.required { arguments.append(acmSample(argument, of: spec)) }
    switch spec.id {
    case "keys.create": arguments += ["--scope", "dashboard"]
    case "peer.address": arguments += ["--tailscale", "100.101.102.103"]
    case "settings.reset": arguments += ["display.theme"]
    default: break
    }
    return arguments
}

private func testCLIEveryCommandParses() {
    for spec in VisualizerCommands.all {
        let arguments = acmMinimalArguments(spec)
        guard case .run(let invocation) = VisualizerCLIParser.parse(arguments) else {
            acmExpect(false, "\(arguments.joined(separator: " ")) parses")
            return
        }
        acmExpect(invocation.spec.words == spec.words, "\(arguments.joined(separator: " ")) parses as \(spec.displayName)")
        for (key, value) in spec.fixedArgs {
            acmExpect(invocation.requestArgs[key] as? String == value, "\(spec.displayName) sends its fixed \(key)")
        }
        for alias in spec.aliases where spec.arguments.allSatisfy({ !$0.required }) {
            guard case .run(let aliased) = VisualizerCLIParser.parse(alias) else {
                acmExpect(false, "the alias \(alias.joined(separator: " ")) parses")
                return
            }
            acmExpect(aliased.spec.id == spec.id, "the alias \(alias.joined(separator: " ")) runs \(spec.id)")
        }
        if let example = spec.example {
            guard let range = example.range(of: "visualizer ") else {
                acmExpect(false, "the example for \(spec.displayName) names the program")
                return
            }
            let words = example[range.upperBound...].split(separator: " ").map(String.init)
            guard case .run(let parsed) = VisualizerCLIParser.parse(words) else {
                acmExpect(false, "the example \"\(example)\" parses")
                return
            }
            acmExpect(parsed.spec.words == spec.words, "the example \"\(example)\" runs \(spec.displayName)")
        }
    }
    let routed = Set(VisualizerCommands.routedIDs)
    acmExpect(!routed.contains("app.launch") && !routed.contains("app.commands"), "launch and commands never reach the app")
    acmExpect(routed.contains("app.doctor") && routed.contains("app.version"), "doctor and version ask the app for its part")
    for id in routed {
        acmExpect(VisualizerCLIResults.appResultType(for: id) != nil, "\(id) has a typed result")
    }
}

private func acmParse(_ words: [String]) -> VisualizerInvocation? {
    if case .run(let invocation) = VisualizerCLIParser.parse(words) { return invocation }
    return nil
}

private func acmParseFailure(_ words: [String]) -> VisualizerCLIError? {
    if case .failure(let error, _, _) = VisualizerCLIParser.parse(words) { return error }
    return nil
}

private func testCLIParserEdges() {
    let lan = acmParse(["network", "dashboard", "lan", "on"])
    acmExpect(lan?.spec.id == "settings.set" && lan?.requestArgs["id"] as? String == "network.dashboard.lan"
              && lan?.requestArgs["value"] as? String == "on", "the longest spelling wins: network dashboard lan on")
    acmExpect(acmParse(["network", "dashboard", "OFF"])?.requestArgs["id"] as? String == "network.dashboard",
              "network dashboard off is the dashboard switch, and choices ignore case")
    acmExpect(acmParse(["network", "dashboard", "OFF"])?.requestArgs["value"] as? String == "off", "and the value is normalised")
    acmExpect(acmParse(["network", "other-mac", "on"])?.requestArgs["id"] as? String == "network.other-mac", "network other-mac on exists")
    let peerOn = acmParse(["peer", "on"])
    acmExpect(peerOn?.requestArgs["id"] as? String == "network.other-mac" && peerOn?.requestArgs["value"] as? String == "on",
              "peer on is settings.set network.other-mac on")
    acmExpect(acmParse(["keys"])?.spec.id == "keys.list" && acmParse(["peers"])?.spec.id == "peer.status"
              && acmParse(["network"])?.spec.id == "network.status" && acmParse(["settings"])?.spec.id == "settings.list",
              "bare group words run their read command")

    let anywhere = acmParse(["--json", "keys", "--yes", "create", "phone", "--scope=dashboard", "--socket=/x/control.sock", "--scope", "peer"])
    acmExpect(anywhere?.json == true && anywhere?.yes == true && anywhere?.socket == "/x/control.sock",
              "global flags are accepted anywhere, with = or a separate value")
    acmExpect(anywhere?.requestArgs["scope"] as? [String] == ["dashboard", "peer"], "a repeatable option collects every value")
    acmExpect(anywhere?.requestArgs["socket"] == nil && anywhere?.requestArgs["json"] == nil, "global flags never reach the app")

    let usage = acmParse(["usage", "--grain", "day", "--from", "2026-09-01", "--to", "2026-09-07", "--source", "a", "--source", "b", "--group", "model"])
    let usageArgs: [String: Any] = ["grain": "day", "from": "2026-09-01", "to": "2026-09-07", "source": ["a", "b"], "group": ["model"]]
    acmExpect(usage.map { NSDictionary(dictionary: $0.requestArgs).isEqual(to: usageArgs) } == true,
              "usage options travel by their table names, --to included (got \(usage?.requestArgs ?? [:]))")
    let series = acmParse(["series", "--grain", "week", "--from", "2026-W36", "--to", "2026-W39", "--source", "a", "--group", "model"])
    let seriesArgs: [String: Any] = ["grain": "week", "from": "2026-W36", "to": "2026-W39", "source": ["a"], "group": "model"]
    acmExpect(series.map { NSDictionary(dictionary: $0.requestArgs).isEqual(to: seriesArgs) } == true,
              "series sends its period exactly, --to included (got \(series?.requestArgs ?? [:]))")
    acmExpect(acmParse(["sessions", "--all"])?.requestArgs["all"] as? Bool == true, "a bare flag travels as true")
    acmExpect(acmParse(["backups", "create", "--to", "somewhere"])?.requestArgs["to"] == nil, "backups create --to stays in the CLI")
    acmExpect(acmParse(["peer", "key", "set", "--from-file", "k.txt"])?.requestArgs["from-file"] == nil, "--from-file stays in the CLI")
    acmExpect(acmParse(["providers", "key", "set", "deepseek", "--from-file", "k.txt"])?.requestArgs["from-file"] == nil,
              "and for a provider key too")
    acmExpect(acmParse(["launch", "--wait", "--app", "/x/visualizer.app"])?.requestArgs.isEmpty == true,
              "launch's --wait and --app are the CLI's own")
    // Client-side options are decided per command, and name real options.
    for (id, names) in VisualizerInvocation.clientSideOptions {
        let specs = VisualizerCommands.all.filter { $0.id == id }
        acmExpect(!specs.isEmpty, "the client-side table names a real command: \(id)")
        for spec in specs {
            for name in names {
                acmExpect(spec.options.contains { $0.name == name }, "\(id) has the client-side option --\(name)")
            }
        }
    }
    for spec in VisualizerCommands.all where VisualizerInvocation.clientSideOptions[spec.id] == nil {
        for option in spec.options {
            acmExpect(!VisualizerInvocation.isClientSide(option.name, of: spec), "\(spec.id) --\(option.name) reaches the app")
        }
    }

    let failures: [([String], String, VisualizerExit)] = [
        (["keys", "create", "phone"], "missing_option", .usage),
        (["keys", "create", "Phone!", "--scope", "dashboard"], "invalid_name", .usage),
        (["keys", "create", "phone", "--scope", "admin"], "invalid_value", .usage),
        (["keys", "create", "phone", "--scope", "dashboard", "--expires", "2026-13-01"], "invalid_value", .usage),
        (["keys", "create", "phone", "--scope", "dashboard", "--expires", "30d", "--expires", "12h"], "repeated_option", .usage),
        (["keys", "create"], "missing_argument", .usage),
        (["settings", "set", "display.theme", "purple"], "invalid_value", .usage),
        (["settings", "get", "display.nothing"], "unknown_setting", .notFound),
        (["settings", "reset", "display.theme", "--page", "display"], "invalid_value", .usage),
        (["settings", "reset"], "missing_argument", .usage),
        (["history", "clea"], "unknown_command", .usage),
        (["peer", "key"], "unknown_command", .usage),
        (["reports"], "unknown_command", .usage),
        (["keys", "creat", "phone"], "unknown_command", .usage),
        (["frobnicate"], "unknown_command", .usage),
        (["status", "extra"], "unexpected_argument", .usage),
        (["status", "-x"], "unknown_option", .usage),
        (["status", "--all"], "unknown_option", .usage),
        (["sessions", "--all=yes"], "invalid_value", .usage),
        (["history", "--weeks", "zero"], "invalid_value", .usage),
        (["peer", "address"], "missing_option", .usage),
        (["peer", "address", "--lan", "8.8.8.8"], "invalid_value", .usage),
        (["budgets", "set", "openrouter", "ten"], "invalid_value", .usage),
        (["network", "dashboard"], "missing_argument", .usage),
        (["network", "dashboard", "maybe"], "invalid_value", .usage),
        (["keys", "list", "--json=yes"], "invalid_value", .usage),
        (["access-log", "--listener", "browser"], "invalid_value", .usage),
    ]
    for (words, code, exit) in failures {
        let error = acmParseFailure(words)
        acmExpect(error?.failure.code == code && error?.failure.exit == exit,
                  "\(words.joined(separator: " ")) is refused as \(code) (got \(error?.failure.code ?? "a run"))")
    }
    acmExpect(acmParseFailure(["peer", "key"])?.suggestions == ["peer key set", "peer key remove", "peer key retry"],
              "an unfinished group lists its commands, never falls through to peer status")
    acmExpect(acmParseFailure(["network", "dashboard"])?.suggestions.contains("network dashboard lan") == true,
              "a group spelling missing its value lists the longer spellings too")

    let pageReset = acmParse(["settings", "reset", "--page", "display"])
    acmExpect(pageReset?.isDestructive == true, "settings reset --page is destructive")
    acmExpect(acmParse(["settings", "reset", "display.theme"])?.isDestructive == false, "settings reset <id> is not")

    // Every group word followed by a junk word is a usage error, never a
    // silent fall-through to the group's read command.
    for group in VisualizerCommands.topLevelWords where VisualizerCLIParser.isGroup([group]) {
        let error = acmParseFailure([group, "zzjunk"])
        acmExpect(error?.failure.code == "unknown_command" || error?.failure.code == "unexpected_argument"
                  || error?.failure.code == "invalid_value" || error?.failure.code == "unknown_setting",
                  "\(group) zzjunk is refused (got \(error?.failure.code ?? "a run"))")
        acmExpect(error?.failure.exit == .usage || error?.failure.exit == .notFound, "\(group) zzjunk exits 2")
    }
}

private func testCLIHelpWorksEverywhereWithoutTheApp() {
    let harness = ACMHarness()
    defer { harness.close() }
    let recorder = ACMRecorder()
    let context = harness.context(recorder: recorder)
    func run(_ words: [String]) -> VisualizerCLIOutcome {
        VisualizerCLI.run(words + ["--socket", harness.missingSocket], context: context)
    }

    for words in [[], ["--help"], ["-h"], ["help"]] {
        let outcome = run(words)
        acmExpect(outcome.exit == .ok && outcome.stdout.contains("EXIT CODES") && outcome.stdout.contains("GLOBAL FLAGS"),
                  "visualizer \(words.joined(separator: " ")) prints the overview")
    }
    for spec in VisualizerRenderProbe.distinct {
        for words in [spec.words + ["--help"], ["help"] + spec.words] {
            let outcome = run(words)
            acmExpect(outcome.exit == .ok, "\(words.joined(separator: " ")) exits 0 without the app (got \(outcome.exit))")
            acmExpect(outcome.stdout.contains("visualizer \(spec.displayName)"), "\(words.joined(separator: " ")) names the command")
        }
        let json = run(["--json"] + spec.words + ["--help"])
        let envelope = acmJSON(json.stdout)
        acmExpect(json.exit == .ok && envelope?["command"] as? String == "help" && envelope?["ok"] as? Bool == true,
                  "\(spec.displayName) --help --json is a help envelope")
    }
    // The help says what the app does: `backups restore` puts back the
    // newest backup, and --id only guards a retry (the app refuses an id that
    // is no longer the newest); `keys revoke` is safe to repeat.
    let restoreHelp = run(["backups", "restore", "--help"]).stdout
    acmExpect(restoreHelp.contains("Put back the newest automatic backup")
              && restoreHelp.contains("Restore only if this is still the newest backup (safe to retry)")
              && !restoreHelp.contains("The backup to restore, from backups list"),
              "backups restore --help says the newest is restored and --id is a retry guard:\n\(restoreHelp)")
    acmExpect(run(["keys", "revoke", "--help"]).stdout.contains("(safe to repeat)"), "keys revoke --help says it is safe to repeat")
    let groups = Set(VisualizerCommands.all.flatMap { [$0.words] + $0.aliases }.flatMap { spelling in
        (1..<max(1, spelling.count)).map { Array(spelling.prefix($0)) }
    }).filter(VisualizerCLIParser.isGroup)
    acmExpect(groups.contains(["keys"]) && groups.contains(["network", "dashboard"]) && groups.contains(["peer", "key"]),
              "the groups include keys, network dashboard and peer key")
    for group in groups {
        for words in [group + ["--help"], ["help"] + group] {
            let outcome = run(words)
            acmExpect(outcome.exit == .ok, "\(words.joined(separator: " ")) exits 0")
            for child in VisualizerCLIParser.commands(under: group) {
                acmExpect(outcome.stdout.contains(child.displayName), "\(words.joined(separator: " ")) lists \(child.displayName)")
            }
        }
    }
    let keysHelp = run(["keys", "--help"])
    acmExpect(keysHelp.stdout.contains("keys create") && keysHelp.stdout.contains("keys revoke"),
              "keys --help shows the group, not only keys list")
    let commands = run(["commands", "--json"])
    let document = acmJSON(commands.stdout)?["result"] as? [String: Any]
    acmExpect(commands.exit == .ok && (document?["commands"] as? [[String: Any]])?.count == VisualizerRenderProbe.distinct.count,
              "commands --json lists every command")
    acmExpect((document?["exitCodes"] as? [[String: Any]])?.map { $0["code"] as? Int ?? -1 } == [0, 1, 2, 3, 4, 5, 6],
              "and every exit code")
    let descriptors = (document?["commands"] as? [[String: Any]]) ?? []
    for descriptor in descriptors {
        for key in ["id", "words", "aliases", "group", "summary", "arguments", "options", "destructive", "secretFromStdin",
                    "clientOnly", "worksWithoutApp", "reachesApp"] {
            acmExpect(descriptor[key] != nil, "each command descriptor carries \(key) (\(descriptor["id"] ?? "?"))")
        }
        for option in descriptor["options"] as? [[String: Any]] ?? [] {
            acmExpect(option["clientSide"] is Bool, "each option says whether it stays in the CLI")
        }
    }
    func descriptor(_ words: [String]) -> [String: Any]? {
        descriptors.first { $0["words"] as? [String] == words }
    }
    func option(_ name: String, of words: [String]) -> [String: Any]? {
        (descriptor(words)?["options"] as? [[String: Any]])?.first { $0["name"] as? String == name }
    }
    acmExpect(descriptor(["launch"])?["clientOnly"] as? Bool == true && descriptor(["keys", "list"])?["clientOnly"] as? Bool == false,
              "clientOnly is the documented field: launch works without the app, keys list does not")
    acmExpect(option("to", of: ["backups", "create"])?["clientSide"] as? Bool == true
              && option("to", of: ["usage"])?["clientSide"] as? Bool == false
              && option("from-file", of: ["peer", "key", "set"])?["clientSide"] as? Bool == true,
              "backups create --to stays in the CLI; usage --to reaches the app")
    acmExpect(harness.router.calls.isEmpty && recorder.transports == 0, "help and commands never even open a connection")
}

/// The distinct spellings, in table order (network switches share an id).
private enum VisualizerRenderProbe {
    static var distinct: [CLICommandSpec] {
        var seen = Set<String>()
        return VisualizerCommands.all.filter { seen.insert($0.displayName).inserted }
    }
}

private func testCLITypedResultsRoundTripAndRefuseDrift() {
    for id in VisualizerCommands.routedIDs where id != "backups.create" {
        guard let canonical = ACMCanonical.result(for: id), let type = VisualizerCLIResults.appResultType(for: id) else {
            acmExpect(false, "\(id) has a canonical answer and a typed result")
            return
        }
        guard let decoded = type.init(json: canonical.json) else {
            acmExpect(false, "\(id): the canonical answer decodes as \(type)")
            return
        }
        acmExpect(NSDictionary(dictionary: decoded.json).isEqual(to: canonical.json), "\(id): \(type) round-trips through JSON")
        acmExpect(ControlWire.jsonData(canonical.json) != nil, "\(id): the answer is valid JSON for the wire")
        // Schema stability: a field is either required (dropping it fails the
        // decode) or optional, and an optional field is still written — as
        // null — so an agent never sees a key come and go.
        for key in canonical.json.keys {
            var mutated = canonical.json
            mutated.removeValue(forKey: key)
            guard let decodedWithout = type.init(json: mutated) else { continue }
            acmExpect(decodedWithout.json[key] is NSNull, "\(id): the optional field \(key) is written as null when missing")
        }
    }
    let staged = BackupStagedResult(stagedPath: "/x/visualizer-export-1/f.visualizerbackup", fileName: "f.visualizerbackup", sizeBytes: 5)
    acmExpect(BackupStagedResult(json: staged.json) == staged, "the staged-backup answer round-trips")

    // Types are strict: a boolean never reads as a number, and the reverse.
    var listener = ACMCanonical.listener("dashboard", port: 8077).json
    listener["enabled"] = 1
    acmExpect(ListenerStatus(json: listener) == nil, "a number where a boolean belongs is refused")
    var row = ACMCanonical.phone.json
    row["createdAt"] = 5
    acmExpect(KeyRow(json: row) == nil, "a number where a date belongs is refused")
    row = ACMCanonical.phone.json
    row["createdAt"] = "yesterday"
    acmExpect(KeyRow(json: row) == nil, "an unparseable date is refused")
    var counts = SessionCounts(working: 1, available: 0, total: 1).json
    counts["total"] = true
    acmExpect(SessionCounts(json: counts) == nil, "a boolean where a number belongs is refused")
    var setting = ACMCanonical.settingRow("display.theme", .string("retro")).json
    setting["value"] = 3
    acmExpect(SettingRow(json: setting) == nil, "a setting value of the wrong type is refused")
    setting["value"] = NSNull()
    acmExpect(SettingRow(json: setting) != nil && SettingRow(json: setting)?.value == nil,
              "a null setting value is unknown, not a default")
}

/// The machines the parity commands answer with (#192); the fixtures hold the same rows.
private let acmMachines = [
    PeerMachineRow(id: "first", name: "Studio", localName: "Studio", enabled: true, lanAddress: "192.168.1.20",
                   tailscaleAddress: "100.101.102.103", keyStored: true, keyStatus: "ready", connection: "live"),
    PeerMachineRow(id: "m0123456789ab", name: "Linux server", localName: "Linux server", enabled: true, lanAddress: "",
                   tailscaleAddress: "100.101.102.104", keyStored: false, keyStatus: "missing", connection: "unreachable"),
]
private let acmModel = SelfHostedModelRow(host: "lab-node.local", model: "default", name: "Lab model",
                                          prices: ["0.5", "1.5", "", ""], priceSource: "user", tokens: 1200)

private struct ACMCase {
    let id: String
    let arguments: [String]
    var stdin: String?
}

private func acmCases(_ harness: ACMHarness) -> [ACMCase] {
    let importFile = harness.workingFolder.appendingPathComponent("from-laptop.\(UsageLedgerBackup.fileExtension)")
    if !FileManager.default.fileExists(atPath: importFile.path) {
        acmExpect(FileManager.default.createFile(atPath: importFile.path, contents: Data("backup".utf8)), "an import fixture")
    }
    return [
        ACMCase(id: "status", arguments: ["status"]),
        ACMCase(id: "sessions.list", arguments: ["sessions", "--all"]),
        ACMCase(id: "usage", arguments: ["usage", "--grain", "day", "--from", "2026-09-01", "--to", "2026-09-07",
                                         "--source", "claude-code.transcript_usage.v1", "--group", "model"]),
        ACMCase(id: "series", arguments: ["series", "--grain", "day", "--last", "7"]),
        ACMCase(id: "pricing", arguments: ["pricing"]),
        ACMCase(id: "reports.list", arguments: ["reports", "list"]),
        ACMCase(id: "reports.show", arguments: ["reports", "show", "tok_example"]),
        ACMCase(id: "limits", arguments: ["limits"]),
        ACMCase(id: "balances", arguments: ["balances"]),
        ACMCase(id: "history", arguments: ["history", "--weeks", "2"]),
        ACMCase(id: "peer.status", arguments: ["peer", "status"]),
        ACMCase(id: "access-log.list", arguments: ["access-log", "--limit", "5"]),
        ACMCase(id: "access-log.clear", arguments: ["access-log", "clear", "--yes"]),
        ACMCase(id: "blob-world.status", arguments: ["blob-world"]),
        ACMCase(id: "settings.list", arguments: ["settings", "list", "--page", "display"]),
        ACMCase(id: "settings.get", arguments: ["settings", "get", "display.theme"]),
        ACMCase(id: "settings.set", arguments: ["settings", "set", "display.theme", "standard"]),
        ACMCase(id: "settings.reset", arguments: ["settings", "reset", "display.theme"]),
        ACMCase(id: "network.status", arguments: ["network", "status"]),
        ACMCase(id: "peer.address", arguments: ["peer", "address", "--tailscale", "100.101.102.103"]),
        ACMCase(id: "peer.key.set", arguments: ["peer", "key", "set", "--yes"], stdin: acmSecret + "\n"),
        ACMCase(id: "peer.key.remove", arguments: ["peer", "key", "remove", "--yes"]),
        ACMCase(id: "keys.list", arguments: ["keys", "list"]),
        ACMCase(id: "keys.create", arguments: ["keys", "create", "phone", "--scope", "dashboard", "--yes"]),
        ACMCase(id: "keys.revoke", arguments: ["keys", "revoke", "phone", "--yes"]),
        ACMCase(id: "keys.rename", arguments: ["keys", "rename", "phone", "tablet"]),
        ACMCase(id: "providers.list", arguments: ["providers", "list"]),
        ACMCase(id: "providers.directory", arguments: ["providers", "directory"]),
        ACMCase(id: "providers.key.set", arguments: ["providers", "key", "set", "deepseek", "--yes"], stdin: "provider-key-fixture\n"),
        ACMCase(id: "providers.key.remove", arguments: ["providers", "key", "remove", "deepseek", "--yes"]),
        ACMCase(id: "providers.refresh", arguments: ["providers", "refresh", "all"]),
        ACMCase(id: "budgets.list", arguments: ["budgets", "list"]),
        ACMCase(id: "budgets.set", arguments: ["budgets", "set", "openrouter", "25"]),
        ACMCase(id: "budgets.remove", arguments: ["budgets", "remove", "openrouter"]),
        ACMCase(id: "names.list", arguments: ["names", "list"]),
        ACMCase(id: "names.set", arguments: ["names", "set", "http://lab-node.local:8000", "Lab node"]),
        ACMCase(id: "names.remove", arguments: ["names", "remove", "http://lab-node.local:8000"]),
        ACMCase(id: "peer.machines.list", arguments: ["peer", "machines"]),
        ACMCase(id: "peer.machines.add", arguments: ["peer", "machines", "add"]),
        ACMCase(id: "peer.machines.remove", arguments: ["peer", "machines", "remove", "m0123456789ab", "--yes"]),
        ACMCase(id: "peer.machines.set", arguments: ["peer", "machines", "set", "m0123456789ab", "--name", "Linux server", "--view", "on"]),
        ACMCase(id: "peer.key.retry", arguments: ["peer", "key", "retry"]),
        ACMCase(id: "display.reset", arguments: ["display", "reset", "--yes"]),
        ACMCase(id: "dashboard.open", arguments: ["dashboard", "open"]),
        ACMCase(id: "names.models.list", arguments: ["names", "models"]),
        ACMCase(id: "names.models.set", arguments: ["names", "models", "set", "http://lab-node.local:8000", "default", "Lab model",
                                                    "--input", "0.5", "--output", "1.5"]),
        ACMCase(id: "names.models.remove", arguments: ["names", "models", "remove", "http://lab-node.local:8000", "default"]),
        ACMCase(id: "projects.group.create", arguments: ["projects", "group", "create", "suite"]),
        ACMCase(id: "projects.group.rename", arguments: ["projects", "group", "rename", "suite", "tools"]),
        ACMCase(id: "projects.group.add", arguments: ["projects", "group", "add", "suite", "visualizer"]),
        ACMCase(id: "projects.group.remove", arguments: ["projects", "group", "remove", "suite", "visualizer"]),
        ACMCase(id: "projects.group.delete", arguments: ["projects", "group", "delete", "suite"]),
        ACMCase(id: "projects.group.list", arguments: ["projects", "group", "list"]),
        ACMCase(id: "profiles.list", arguments: ["profiles", "list"]),
        ACMCase(id: "profiles.archive", arguments: ["profiles", "archive", "builder"]),
        ACMCase(id: "profiles.unarchive", arguments: ["profiles", "unarchive", "builder"]),
        ACMCase(id: "projects.list", arguments: ["projects", "list"]),
        ACMCase(id: "projects.assign", arguments: ["projects", "assign", "alpha", "visualizer"]),
        ACMCase(id: "projects.unassign", arguments: ["projects", "unassign", "beta"]),
        ACMCase(id: "backups.list", arguments: ["backups", "list"]),
        ACMCase(id: "backups.create", arguments: ["backups", "create", "--to", harness.output.path]),
        ACMCase(id: "backups.import", arguments: ["backups", "import", importFile.lastPathComponent]),
        ACMCase(id: "backups.restore", arguments: ["backups", "restore", "--yes"]),
        ACMCase(id: "history.clear", arguments: ["history", "clear", "--yes"]),
        ACMCase(id: "history.recheck", arguments: ["history", "recheck"]),
        ACMCase(id: "app.quit", arguments: ["quit"]),
        ACMCase(id: "app.doctor", arguments: ["doctor"]),
        ACMCase(id: "app.version", arguments: ["version"]),
        ACMCase(id: "cli.status", arguments: ["cli", "status"]),
        ACMCase(id: "cli.install", arguments: ["cli", "install"]),
        ACMCase(id: "cli.remove", arguments: ["cli", "remove", "--yes"]),
    ]
}

private func testCLIEnvelopeSnapshotsForEveryRoutedCommand() {
    let harness = ACMHarness()
    defer { harness.close() }
    let cases = acmCases(harness)
    acmExpect(Set(cases.map(\.id)) == Set(VisualizerCommands.routedIDs),
              "every routed command has a snapshot case (missing \(Set(VisualizerCommands.routedIDs).subtracting(cases.map(\.id)).sorted()))")

    for item in cases {
        // JSON mode: one envelope on stdout, nothing on stderr.
        for file in (try? FileManager.default.contentsOfDirectory(atPath: harness.output.path)) ?? [] {
            try? FileManager.default.removeItem(at: harness.output.appendingPathComponent(file))
        }
        harness.router.reset()
        let json = harness.run(["--json"] + item.arguments, context: harness.context(stdin: item.stdin))
        let expectedExit: VisualizerExit = item.id == "series" ? .partial : .ok
        acmExpect(json.exit == expectedExit, "\(item.id) --json exits \(expectedExit.rawValue) (got \(json.exit.rawValue): \(json.stdout))")
        acmExpect(json.stderr.isEmpty, "\(item.id) --json writes nothing to stderr")
        guard let envelope = acmJSON(harness.normalize(json.stdout)) else {
            acmExpect(false, "\(item.id) --json prints one JSON document")
            return
        }
        acmExpect(envelope["schema"] as? String == VisualizerCommands.jsonSchema && envelope["ok"] as? Bool == true,
                  "\(item.id): the envelope carries the schema and ok")
        acmExpect((envelope["partial"] as? Bool ?? false) == (expectedExit == .partial), "\(item.id): partial is flagged exactly when exit is 5")
        acmCheckFixture(item.id, envelope)
        if let output = VisualizerCLIResults.outputType(for: item.id), let result = envelope["result"] as? [String: Any] {
            acmExpect(output.init(json: result) != nil, "\(item.id): the printed result decodes as \(output)")
        }
        let calls = harness.router.calls
        if item.id == "app.doctor" {
            // doctor also asks which copy is running, for its own checks.
            acmExpect(calls.map(\.command) == ["app.doctor", "app.version"], "doctor asks for the app's checks, then its version")
        } else {
            acmExpect(calls.count == 1 && calls.first?.command == item.id, "\(item.id) reached the app exactly once as \(item.id)")
        }
        let spec = VisualizerCommands.all.first { $0.id == item.id }
        if spec?.destructive == true || spec?.sharesSecret == true {
            acmExpect(calls.first?.args["confirmed"] as? Bool == true, "\(item.id) sends confirmed=true with --yes")
        }
        let printed = json.stdout + json.stderr
        if item.id == "keys.create" {
            acmExpect(printed.components(separatedBy: acmSecret).count == 2, "keys create prints the secret exactly once")
        } else {
            acmExpect(!printed.contains(acmSecret) && !printed.contains("provider-key-fixture"), "\(item.id) never prints a secret")
        }

        // Human mode: the same exit, readable text from the typed result.
        for file in (try? FileManager.default.contentsOfDirectory(atPath: harness.output.path)) ?? [] {
            try? FileManager.default.removeItem(at: harness.output.appendingPathComponent(file))
        }
        let human = harness.run(item.arguments, context: harness.context(stdin: item.stdin))
        acmExpect(human.exit == expectedExit, "\(item.id) exits \(expectedExit.rawValue) in human mode too")
        acmExpect(!human.stdout.isEmpty && !human.stdout.contains("could not read every field"),
                  "\(item.id) renders from its typed result:\n\(human.stdout)")
        acmExpect(!human.stdout.hasPrefix("{") || ["usage", "series", "pricing", "reports.list", "reports.show"].contains(item.id),
                  "\(item.id) prints readable text, not JSON")
        if item.id == "keys.create" {
            acmExpect(human.stdout.contains("\n\(acmSecret)\n") && human.stdout.contains("shown once")
                      && human.stdout.contains("http://100.101.102.103:8077/login"),
                      "keys create prints the secret on its own line, says it is shown once, and gives the URL")
        }
        if item.id == "status" {
            acmExpect(human.stdout.contains("Claude 5-hour 42%") && human.stdout.contains("Tailscale closed: create a key first"),
                      "status reads in the dashboard's words and says why a network is closed:\n\(human.stdout)")
            // F6-4: the Overview's Alerts and Recent events, as the panel says them.
            acmExpect(human.stdout.contains("\nAlerts:\n  critical  visualizer (Claude): Context 92% full (250K)\n"
                                            + "  warning   Codex: 5-hour limit at 85%\n")
                      && human.stdout.contains("\nRecent events:\n  2026-09-21 14:13  visualizer (Claude): finished and ready\n"
                                               + "  2026-09-21 14:03  website (Codex): goal accomplished\n"),
                      "status lists the Overview's alerts and recent events:\n\(human.stdout)")
        }
        if item.id == "network.status" {
            acmExpect(human.stdout.contains(AccessKeyHints.privateFileCommand(scope: "dashboard"))
                      && acmBareKeysCreate(human.stdout).isEmpty,
                      "a network closed for want of a key names the command that opens it, in the private-file form")
        }
    }

    // The staged backup was moved and its folder removed; the import copy too.
    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: harness.staging.path)) ?? ["?"]
    acmExpect(leftovers.isEmpty, "no staging folder is left behind (found \(leftovers))")

    // The not-running error envelope is pinned as well.
    let stopped = VisualizerCLI.run(["--json", "status", "--socket", harness.missingSocket], context: harness.context())
    acmExpect(stopped.exit == .unavailable, "status without the app exits 3")
    if let envelope = acmJSON(stopped.stdout) { acmCheckFixture("error.not-running", envelope) }
}

private func testCLIExitCodesForEveryFailureKind() {
    let harness = ACMHarness()
    defer { harness.close() }
    let kinds: [(ControlReply, VisualizerExit, String)] = [
        (.failure(.failed("keychain_write_failed", "The key could not be saved.")), .failed, "keychain_write_failed"),
        (.failure(.usage("invalid_value", "No.")), .usage, "invalid_value"),
        (.failure(.unavailable("data_unavailable", "Not yet.")), .unavailable, "data_unavailable"),
        (.failure(.refused("disclosure_required", "Accept the disclosure first.",
                           detail: ["disclosure": "GLM limits are read with the key already in OpenCode."])), .refused, "disclosure_required"),
        (.failure(.notFound("key_not_found", "No active key is named \"phone\".")), .notFound, "key_not_found"),
    ]
    for (reply, exit, code) in kinds {
        harness.router.override("status", reply)
        let json = harness.run(["status", "--json"])
        let envelope = acmJSON(json.stdout)
        let error = envelope?["error"] as? [String: Any]
        acmExpect(json.exit == exit && envelope?["ok"] as? Bool == false && error?["code"] as? String == code
                  && error?["exit"] as? Int == Int(exit.rawValue),
                  "\(code) exits \(exit.rawValue) with an error envelope (got \(json.exit.rawValue): \(json.stdout))")
        let human = harness.run(["status"])
        acmExpect(human.exit == exit && human.stdout.isEmpty && human.stderr.hasPrefix("visualizer: "),
                  "\(code) in human mode is one error line on stderr")
        if code == "disclosure_required" {
            acmExpect((error?["detail"] as? [String: String])?["disclosure"] != nil, "the disclosure text rides in the envelope")
            acmExpect(human.stderr.contains("GLM limits are read"), "and is shown to a person")
        }
    }
    let partialStatus = ACMCanonical.result(for: "status")!.json
    harness.router.override("status", .ok(partialStatus, partial: true))
    let partial = harness.run(["status", "--json"])
    acmExpect(partial.exit == .partial && acmJSON(partial.stdout)?["partial"] as? Bool == true, "partial coverage exits 5 and says so")
    let partialHuman = harness.run(["status"])
    acmExpect(partialHuman.exit == .partial && partialHuman.stdout.contains("Sessions:") && partialHuman.stderr.contains("partial"),
              "a partial answer is still printed, with a note")
    harness.router.override("status", nil)

    let usage = harness.run(["status", "--bogus", "--json"])
    acmExpect(usage.exit == .usage && (acmJSON(usage.stdout)?["error"] as? [String: Any])?["code"] as? String == "unknown_option",
              "a bad flag exits 2")
    let notRunning = VisualizerCLI.run(["keys", "list", "--socket", harness.missingSocket], context: harness.context())
    acmExpect(notRunning.exit == .unavailable
              && notRunning.stderr == "visualizer is not running. Start it with: visualizer launch\n",
              "not running exits 3 with the exact sentence (got \(notRunning.stderr))")
    let envVariable = VisualizerCLI.run(["keys", "list"], context: {
        var context = harness.context()
        context.environment[ControlChannel.socketEnvironmentKey] = harness.socketURL.path
        return context
    }())
    acmExpect(envVariable.exit == .ok, "\(ControlChannel.socketEnvironmentKey) points the CLI at a socket")

    // R6 (wave 4): the contract's own comment says what changed from the
    // read-only CLI — 4 no longer covers "not found" (now 6), and 1 is new.
    let contract = acmSource("Sources/ClaudeVisualizerCore/ControlProtocol.swift")
    acmExpect(!contract.isEmpty && !contract.contains("(0, 2, 3, 4, 5 keep their meaning)")
              && contract.contains("0, 2, 3 and 5 keep their legacy meaning; 4 no longer covers \"not found\",")
              && contract.contains("which is now 6; and 1 is new"),
              "the exit-code comment says 4 no longer covers not-found (now 6) and 1 is new")
    acmExpect(VisualizerExit.notFound.rawValue == 6 && VisualizerExit.refused.rawValue == 4 && VisualizerExit.failed.rawValue == 1,
              "and the codes are what it says")
}

private func testCLIDestructiveCommandsNeedConfirmation() {
    let harness = ACMHarness()
    defer { harness.close() }
    var destructive = VisualizerCommands.all.filter(\.destructive).map(acmMinimalArguments)
    destructive.append(["settings", "reset", "--page", "display"])
    for words in destructive {
        harness.router.reset()
        let recorder = ACMRecorder()
        let refused = harness.run(words, context: harness.context(recorder: recorder))
        acmExpect(refused.exit == .refused && refused.stderr.contains("--yes"),
                  "\(words.joined(separator: " ")) without --yes and without a terminal exits 4")
        let json = harness.run(words + ["--json"], context: harness.context(terminal: true, answer: "yes", recorder: recorder))
        acmExpect(json.exit == .refused
                  && (acmJSON(json.stdout)?["error"] as? [String: Any])?["code"] as? String == ControlClientError.confirmationRequired,
                  "\(words.joined(separator: " ")) --json never prompts, even on a terminal")
        acmExpect(recorder.prompts.isEmpty, "no prompt was shown")
        acmExpect(harness.router.calls.isEmpty, "the app was never asked (\(words.joined(separator: " ")))")

        let declined = harness.run(words, context: harness.context(terminal: true, answer: "no", recorder: recorder))
        acmExpect(declined.exit == .refused && recorder.prompts.last?.contains("Type yes to continue") == true,
                  "a terminal is asked, and anything but yes refuses")
        acmExpect(harness.router.calls.isEmpty, "a declined command never reaches the app")

        let confirmed = harness.run(words, context: harness.context(terminal: true, answer: "yes", recorder: recorder))
        acmExpect(confirmed.exit == .ok, "typing yes runs \(words.joined(separator: " ")) (got \(confirmed.stderr))")
        acmExpect(harness.router.calls.last?.args["confirmed"] as? Bool == true, "and tells the app it was confirmed")
    }
    harness.router.reset()
    _ = harness.run(["settings", "reset", "display.theme"])
    acmExpect(harness.router.calls.count == 1 && harness.router.calls[0].args["confirmed"] == nil,
              "resetting one setting needs no confirmation")
}

private func testCLISecretsComeFromStandardInputOnly() {
    let harness = ACMHarness()
    defer { harness.close() }
    let secret = "vz-abcdef-ghjkmn-pqrstv-wxyz01"

    // #192: a secret command never runs without --yes, and never asks for
    // it either: the refusal comes before standard input is read.
    for words in [["peer", "key", "set"], ["providers", "key", "set", "openrouter"]] {
        harness.router.reset()
        let recorder = ACMRecorder()
        for terminal in [false, true] {
            let refused = harness.run(words, context: harness.context(stdin: "\(secret)\n", terminal: terminal, answer: "yes",
                                                                      hidden: secret, recorder: recorder))
            acmExpect(refused.exit == .refused && refused.stderr.contains(AppControlGate.sharesSecretSentence)
                      && refused.stderr.contains("--yes"),
                      "\(words.joined(separator: " ")) without --yes exits 4 and says why: \(refused.stderr)")
        }
        acmExpect(recorder.prompts.isEmpty && recorder.hiddenPrompts.isEmpty, "no prompt of any kind")
        acmExpect(harness.router.calls.isEmpty, "and the app was never asked")
    }

    harness.router.reset()
    let piped = harness.run(["peer", "key", "set", "--yes", "--json"], context: harness.context(stdin: "  \(secret)\n"))
    acmExpect(piped.exit == .ok, "peer key set reads standard input")
    acmExpect(harness.router.calls.first?.args["secret"] as? String == secret, "the trimmed key reaches the app as args.secret")
    acmExpect(!(piped.stdout + piped.stderr).contains(secret), "and is never printed")

    harness.router.reset()
    let provider = harness.run(["providers", "key", "set", "openrouter", "--yes"], context: harness.context(stdin: "provider-secret-1\n"))
    acmExpect(provider.exit == .ok && harness.router.calls.first?.args["secret"] as? String == "provider-secret-1"
              && harness.router.calls.first?.args["provider"] as? String == "openrouter", "providers key set reads standard input")
    acmExpect(!(provider.stdout + provider.stderr).contains("provider-secret-1"), "and never prints the key")

    harness.router.reset()
    for words in [["peer", "key", "set", secret], ["providers", "key", "set", "deepseek", secret]] {
        let refused = harness.run(words + ["--json"])
        acmExpect(refused.exit == .usage, "a key on the command line is refused (\(words.prefix(3).joined(separator: " ")))")
        acmExpect(!(refused.stdout + refused.stderr).contains(secret), "and the refusal never echoes it")
        let human = harness.run(words)
        acmExpect(!(human.stdout + human.stderr).contains(secret), "not in human mode either")
    }
    for words in [[secret], ["keys", secret], ["status", secret], ["keys", "list", secret]] {
        let misplaced = harness.run(words)
        acmExpect(misplaced.exit == .usage && !(misplaced.stdout + misplaced.stderr).contains(secret),
                  "a key pasted in the wrong place is refused without being repeated")
    }
    acmExpect(harness.router.calls.isEmpty, "a refused key never reached the app")

    let keyFile = harness.workingFolder.appendingPathComponent("other-mac.key")
    acmExpect(FileManager.default.createFile(atPath: keyFile.path, contents: Data("\(secret)\n".utf8)), "a key-file fixture")
    harness.router.reset()
    let fromFile = harness.run(["peer", "key", "set", "--from-file", "other-mac.key", "--yes"])
    acmExpect(fromFile.exit == .ok && harness.router.calls.first?.args["secret"] as? String == secret,
              "--from-file reads the key from a file (relative to the current folder)")
    acmExpect(harness.router.calls.first?.args["from-file"] == nil, "and the path never reaches the app")

    harness.router.reset()
    let empty = harness.run(["peer", "key", "set", "--yes", "--json"], context: harness.context(stdin: ""))
    acmExpect(empty.exit == .usage && (acmJSON(empty.stdout)?["error"] as? [String: Any])?["code"] as? String == "secret_required",
              "an empty standard input is a usage error")
    let twoLines = harness.run(["peer", "key", "set", "--yes"], context: harness.context(stdin: "a\nb\n"))
    acmExpect(twoLines.exit == .usage, "a key must be one line")
    let tooLong = harness.run(["peer", "key", "set", "--yes"], context: harness.context(stdin: String(repeating: "k", count: 5000)))
    acmExpect(tooLong.exit == .usage, "an oversized key is refused")
    acmExpect(harness.router.calls.isEmpty, "none of those reached the app")

    let recorder = ACMRecorder()
    let jsonTerminal = harness.run(["peer", "key", "set", "--yes", "--json"], context: harness.context(terminal: true, hidden: secret, recorder: recorder))
    acmExpect(jsonTerminal.exit == .usage && recorder.hiddenPrompts.isEmpty, "--json on a terminal never prompts for a key")
    let typed = harness.run(["peer", "key", "set", "--yes"], context: harness.context(terminal: true, hidden: secret, recorder: recorder))
    acmExpect(typed.exit == .ok && recorder.hiddenPrompts.count == 1 && recorder.hiddenPrompts[0].contains("hidden"),
              "a person at a terminal types the key at a hidden prompt")
    acmExpect(harness.router.calls.last?.args["secret"] as? String == secret && !(typed.stdout + typed.stderr).contains(secret),
              "the typed key reaches the app and is not echoed")
}

private func testCLISettingsListAndDoctorWithoutTheApp() {
    let harness = ACMHarness()
    defer { harness.close() }
    let context = harness.context()

    let json = VisualizerCLI.run(["settings", "list", "--json", "--socket", harness.missingSocket], context: context)
    let envelope = acmJSON(json.stdout)
    let result = envelope?["result"] as? [String: Any]
    let rows = result?["settings"] as? [[String: Any]] ?? []
    acmExpect(json.exit == .unavailable && envelope?["ok"] as? Bool == false
              && (envelope?["error"] as? [String: Any])?["code"] as? String == ControlClientError.notRunning,
              "settings list without the app exits 3 with not_running")
    acmExpect(result?["appRunning"] as? Bool == false && rows.count == SettingsCatalog.all.count,
              "and still lists the whole catalogue (\(rows.count) of \(SettingsCatalog.all.count))")
    acmExpect(rows.allSatisfy { $0["value"] is NSNull && $0["default"] != nil && $0["type"] is String },
              "with every value null, never a guessed default")
    let page = VisualizerCLI.run(["settings", "list", "--page", "network", "--json", "--socket", harness.missingSocket], context: context)
    let pageRows = (acmJSON(page.stdout)?["result"] as? [String: Any])?["settings"] as? [[String: Any]] ?? []
    acmExpect(!pageRows.isEmpty && pageRows.allSatisfy { $0["page"] as? String == "network" }, "--page filters the catalogue")
    let human = VisualizerCLI.run(["settings", "list", "--socket", harness.missingSocket], context: context)
    acmExpect(human.exit == .unavailable && human.stdout.contains("not running") && human.stdout.contains("display.theme"),
              "a person sees the catalogue and why values are missing")

    let doctor = VisualizerCLI.run(["doctor", "--json", "--socket", harness.missingSocket], context: context)
    let checks = ((acmJSON(doctor.stdout)?["result"] as? [String: Any])?["checks"] as? [[String: Any]]) ?? []
    acmExpect(doctor.exit == .unavailable, "doctor without the app exits 3")
    let areas = Set(checks.compactMap { $0["area"] as? String })
    acmExpect(areas == Set(DoctorCheck.areas), "doctor covers every area even without the app (got \(areas.sorted()))")
    acmExpect(checks.contains { $0["area"] as? String == "keychain" && $0["status"] as? String == "not_running" },
              "app-only areas say they wait for the app")
    acmExpect(checks.contains { $0["id"] as? String == "tailscale.address" && $0["status"] as? String == "ok" },
              "the CLI's own Tailscale check runs without the app")
    acmExpect(checks.allSatisfy { DoctorCheck.statuses.contains($0["status"] as? String ?? "") }, "every status is a documented one")

    let running = harness.run(["doctor", "--json"])
    let runningChecks = ((acmJSON(running.stdout)?["result"] as? [String: Any])?["checks"] as? [[String: Any]]) ?? []
    acmExpect(running.exit == .ok && runningChecks.contains { $0["id"] as? String == "notifications.permission" }
              && runningChecks.contains { $0["id"] as? String == "firewall.incoming" },
              "with the app running, its checks and the CLI's are merged")
    acmExpect(!runningChecks.contains { $0["status"] as? String == "not_running" }, "and nothing is marked not running")
}

private func testCLILegacyDispatch() {
    // #192: the read-only HTTP API and its own CLI are retired. The bundled
    // file keeps the name `visualizer-api` (the link points at it), but it
    // always runs the full CLI, whatever name it was started by.
    let executable = acmSource("Sources/VisualizerUsageCLI/main.swift")
    acmExpect(executable.contains("VisualizerCLI.main(") && !executable.contains("ReadOnlyCLI")
              && !executable.contains("usesLegacyAPI"),
              "the executable runs the full CLI only")
    for forbidden in ["FileManager", "UserDefaults", "Process(", "Keychain", "sqlite3"] {
        acmExpect(!executable.contains(forbidden), "the executable never reaches storage: \(forbidden)")
    }
    let harness = ACMHarness()
    defer { harness.close() }
    let api = "/opt/visualizer.app/Contents/Resources/visualizer-api"
    let status = harness.run(["status", "--json"], context: harness.context(executable: api))
    acmExpect(status.exit == .ok, "visualizer-api status is the full CLI's status")
    acmExpect(acmParseFailure(["overview"]) != nil, "the old overview command is gone")
}

private func acmFakeApp(in folder: URL, identifier: String, version: String) -> URL {
    let app = folder.appendingPathComponent("Fake-\(UUID().uuidString.prefix(8)).app", isDirectory: true)
    let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
    acmExpect((try? FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)) != nil, "a fixture bundle")
    let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version, "CFBundleVersion": "65"]
    let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    acmExpect((try? data?.write(to: app.appendingPathComponent("Contents/Info.plist"))) != nil, "its Info.plist")
    acmExpect(FileManager.default.createFile(atPath: resources.appendingPathComponent("visualizer-api").path, contents: Data()),
              "its bundled CLI")
    return app
}

private func testCLIVersionAndLaunch() {
    let harness = ACMHarness()
    defer { harness.close() }
    let ours = acmFakeApp(in: harness.base, identifier: VisualizerLaunchTarget.bundleIdentifier, version: "9.8.7")
    let foreign = acmFakeApp(in: harness.base, identifier: "com.example.other", version: "1.0")
    let oursCLI = ours.appendingPathComponent("Contents/Resources/visualizer-api").path
    let foreignCLI = foreign.appendingPathComponent("Contents/Resources/visualizer-api").path
    let recorder = ACMRecorder()

    acmExpect(VisualizerCLI.version(using: harness.local(executable: oursCLI, recorder: recorder)) == "9.8.7",
              "inside visualizer.app the CLI reports the bundle's version")
    acmExpect(VisualizerCLI.version(using: harness.local(executable: foreignCLI, recorder: recorder)) == VisualizerCLI.sourceCheckoutVersion,
              "inside another app it does not borrow that app's version")
    acmExpect(VisualizerCLI.version(using: harness.local(executable: nil, recorder: recorder)) == VisualizerCLI.sourceCheckoutVersion,
              "a source checkout says so")

    let stopped = VisualizerCLI.run(["version", "--socket", harness.missingSocket], context: harness.context(executable: oursCLI))
    acmExpect(stopped.exit == .ok && stopped.stdout == "visualizer CLI 9.8.7\nvisualizer app: not running\n",
              "version works without the app (got \(stopped.stdout))")
    let dashed = VisualizerCLI.run(["--version", "--socket", harness.missingSocket], context: harness.context(executable: oursCLI))
    acmExpect(dashed.exit == .ok && dashed.stdout == stopped.stdout, "--version is the version command")
    let running = harness.run(["version"], context: harness.context(executable: oursCLI))
    acmExpect(running.exit == .ok && running.stdout.hasPrefix("visualizer CLI 9.8.7\nvisualizer app 1.3.48 (build 126)"),
              "version names both (got \(running.stdout))")
    let runningJSON = acmJSON(harness.run(["version", "--json"], context: harness.context(executable: oursCLI)).stdout)
    let versionResult = runningJSON?["result"] as? [String: Any]
    acmExpect(versionResult?["cli"] as? String == "9.8.7" && versionResult?["appRunning"] as? Bool == true
              && (versionResult?["app"] as? [String: Any])?["version"] as? String == "1.3.48", "and as JSON")

    // The pure resolver, with fixture bundles.
    let info = VisualizerCLILocal.readBundleInfo
    if case .success(.bundle(let url, "bundle")) = VisualizerLaunchTarget.resolve(executablePath: oursCLI, appFlag: nil,
                                                                                   socketOverridden: false, bundleInfo: info) {
        acmExpect(url.standardizedFileURL.path == ours.standardizedFileURL.path, "a CLI inside visualizer.app starts that same app")
    } else {
        acmExpect(false, "a CLI inside visualizer.app resolves to its own bundle")
    }
    acmExpect((try? VisualizerLaunchTarget.resolve(executablePath: foreignCLI, appFlag: nil, socketOverridden: false, bundleInfo: info).get())
              == .launchServices, "a CLI elsewhere asks LaunchServices for the bundle id")
    if case .failure(let failure) = VisualizerLaunchTarget.resolve(executablePath: oursCLI, appFlag: nil, socketOverridden: true, bundleInfo: info) {
        acmExpect(failure.code == "launch_socket_override" && failure.exit == .usage, "a socket override without --app is refused")
    } else {
        acmExpect(false, "a socket override without --app must never start the installed app")
    }
    if case .success(.bundle(let url, "app")) = VisualizerLaunchTarget.resolve(executablePath: nil, appFlag: ours.path,
                                                                                socketOverridden: true, bundleInfo: info) {
        acmExpect(url.path == ours.standardizedFileURL.path, "--app names the copy, even with a socket override")
    } else {
        acmExpect(false, "--app with a visualizer bundle is accepted")
    }
    if case .failure(let failure) = VisualizerLaunchTarget.resolve(executablePath: nil, appFlag: foreign.path, socketOverridden: false,
                                                                   bundleInfo: info) {
        acmExpect(failure.code == "launch_app_invalid" && failure.exit == .usage, "--app with another app is refused")
    } else {
        acmExpect(false, "--app with another bundle id must be refused")
    }
    acmExpect(VisualizerLaunchTarget.enclosingApp(ofExecutable: "/x/visualizer.app/Contents/MacOS/visualizer") == nil,
              "only the bundled CLI's own path counts")
    acmExpect(VisualizerLaunchTarget.launchServices.openArguments == ["-b", VisualizerLaunchTarget.bundleIdentifier],
              "LaunchServices is asked by bundle id")

    // The command, with a fake opener: never the real `open`.
    let alreadyRecorder = ACMRecorder()
    let already = harness.run(["launch", "--app", ours.path], context: harness.context(recorder: alreadyRecorder))
    acmExpect(already.exit == .ok && already.stdout.contains("already running") && alreadyRecorder.opened == [[ours.path]],
              "launch reopens the answering app so its dashboard comes forward")
    let runningOverrideRecorder = ACMRecorder()
    let runningOverride = harness.run(["launch"], context: harness.context(recorder: runningOverrideRecorder))
    acmExpect(runningOverride.exit == .usage && runningOverrideRecorder.opened.isEmpty,
              "even a running socket override requires --app before macOS open")
    let overrideRecorder = ACMRecorder()
    let refused = VisualizerCLI.run(["launch", "--socket", harness.missingSocket],
                                    context: harness.context(executable: oursCLI, recorder: overrideRecorder))
    acmExpect(refused.exit == .usage && overrideRecorder.opened.isEmpty, "launch with --socket and no --app opens nothing")
    let openRecorder = ACMRecorder()
    let opened = VisualizerCLI.run(["launch", "--app", ours.path, "--socket", harness.missingSocket, "--json"],
                                   context: harness.context(recorder: openRecorder))
    acmExpect(opened.exit == .ok && openRecorder.opened.count == 1 && openRecorder.opened[0].first?.hasSuffix(ours.lastPathComponent) == true,
              "launch --app opens that bundle (got \(openRecorder.opened))")
    acmExpect((acmJSON(opened.stdout)?["result"] as? [String: Any])?["method"] as? String == "app", "and says how")
    let waitRecorder = ACMRecorder()
    let waited = VisualizerCLI.run(["launch", "--wait", "--app", ours.path, "--socket", harness.missingSocket],
                                   context: harness.context(recorder: waitRecorder))
    acmExpect(waited.exit == .unavailable && waited.stderr.contains("did not answer"),
              "launch --wait gives up with exit 3 when the app never answers")
    // F6-5: a launch that fails names the click Gatekeeper may be waiting
    // for — a copy macOS has not verified starts only after Open Anyway.
    acmExpect(VisualizerCLI.gatekeeperHint
              == "If macOS says it cannot verify visualizer, open System Settings › Privacy & Security and click Open Anyway.",
              "the Gatekeeper sentence")
    acmExpect(waited.stderr.contains(VisualizerCLI.gatekeeperHint), "a launch that never answers mentions Open Anyway: \(waited.stderr)")
    let failingRecorder = ACMRecorder()
    var failing = harness.context(recorder: failingRecorder)
    failing.local.openApplication = { arguments in
        failingRecorder.opened.append(arguments)
        return 1
    }
    let notOpened = VisualizerCLI.run(["launch", "--app", ours.path, "--socket", harness.missingSocket], context: failing)
    acmExpect(notOpened.exit == .failed && notOpened.stderr.contains("open exited with 1")
              && notOpened.stderr.contains(VisualizerCLI.gatekeeperHint) && failingRecorder.opened.count == 1,
              "a launch macOS refuses (open fails) mentions Open Anyway too: \(notOpened.stderr)")
    let notOpenedJSON = VisualizerCLI.run(["launch", "--app", ours.path, "--socket", harness.missingSocket, "--json"], context: failing)
    acmExpect(((acmJSON(notOpenedJSON.stdout)?["error"] as? [String: Any])?["message"] as? String)?
                .contains("click Open Anyway") == true,
              "and so does its JSON error")
}

/// F6-5 (wave 6): doctor's firewall step also covers a block left by an
/// earlier Deny, which macOS never asks about again; `providers refresh`
/// says it reads balances only, and that GLM and Kimi limits keep their own
/// 15-minute schedule.
private func testCLIDoctorFirewallAndProviderRefreshWords() {
    let harness = ACMHarness()
    defer { harness.close() }
    let step = VisualizerDoctor.firewallStep
    acmExpect(step.contains("click Allow")
              && step.contains("System Settings › Network › Firewall › Options and set visualizer to Allow incoming connections"),
              "the firewall step names the question and the setting that undoes an earlier block: \(step)")
    for (state, status) in [(true as Bool?, "warning"), (nil, "unknown")] {
        var local = harness.local(recorder: ACMRecorder())
        local.firewallEnabled = { state }
        let checks = VisualizerDoctor.localChecks(appRunning: false, app: nil, local: local, environment: [:])
        let firewall = checks.first { $0.id == "firewall.incoming" }
        acmExpect(firewall?.status == status && firewall?.humanStep == step,
                  "firewall \(String(describing: state)): \(status), with the whole step (got \(String(describing: firewall)))")
    }

    guard let refresh = VisualizerCommands.all.first(where: { $0.id == "providers.refresh" }) else {
        acmExpect(false, "providers refresh is in the command table")
        return
    }
    let minutes = Int(DomainTiming.GLM.minimumAttemptInterval / 60)
    acmExpect(minutes == Int(DomainTiming.Kimi.minimumAttemptInterval / 60), "GLM and Kimi share one schedule")
    acmExpect(refresh.summary.contains("DeepSeek, OpenRouter and Nous Portal balances")
              && refresh.summary.contains("GLM and Kimi limits are read on their own \(minutes)-minute schedule")
              && !refresh.summary.contains("balances and limits again"),
              "the summary says what it reads, and that GLM and Kimi keep their schedule: \(refresh.summary)")
    acmExpect(VisualizerCLIRender.helpText(.command(refresh)).contains("\(minutes)-minute schedule"), "and so does its help")
    acmExpect(VisualizerCLIRender.providersRefreshNote.contains("GLM and Kimi limits are read on their own \(minutes)-minute schedule"),
              "the refresh answer's note uses the same schedule")
    let refreshed = harness.run(["providers", "refresh"])
    acmExpect(refreshed.exit == .ok && refreshed.stdout.hasSuffix(VisualizerCLIRender.providersRefreshNote + "\n"),
              "the human answer of a refresh ends with that note:\n\(refreshed.stdout)")
    let listed = harness.run(["providers", "list"])
    acmExpect(listed.exit == .ok && !listed.stdout.contains(VisualizerCLIRender.providersRefreshNote),
              "a plain listing does not carry it")
}

private func testCLIPrivatePathsStayLocal() {
    let harness = ACMHarness()
    defer { harness.close() }
    let storage = acmSource("visualizer/visualizer/ClaudeVisualizer/Services/AppControlStorage.swift")
    acmExpect(!storage.contains("error.localizedDescription"), "backup failures never forward raw filesystem errors")
    let host = acmSource("visualizer/visualizer/ClaudeVisualizer/Services/AppControlRouter.swift")
    acmExpect(host.contains("bundleIdentifier: bundle.bundleIdentifier") && !host.contains("bundleURL.path :"),
              "the real app publishes bundle identity, not its private installation path")
    let username = "private-fixture-user"
    let home = harness.base.appendingPathComponent("Users/" + username)
    try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let app = acmFakeApp(in: home, identifier: VisualizerLaunchTarget.bundleIdentifier, version: "9.8.7")
    let info = VisualizerCLILocal.readBundleInfo(app)!
    let identity = AppInfo(version: info.version!, build: info.build ?? "unknown", bundleIdentifier: info.identifier)
    var status = ACMCanonical.result(for: "status")!.json
    status["app"] = identity.json
    harness.router.override("status", .ok(status))
    harness.router.override("app.version", .ok(VersionResult(app: identity).json))
    var context = harness.context(executable: app.appendingPathComponent("Contents/Resources/visualizer-api").path)
    context.local.currentDirectory = home
    context.local.homeDirectory = home
    func privateOutput(_ outcome: VisualizerCLIOutcome, _ label: String) {
        let output = outcome.stdout + outcome.stderr
        acmExpect(!output.contains(home.path) && !output.contains(username), "\(label) never prints a home prefix or username")
    }
    for json in [false, true] {
        let format = json ? ["--json"] : []
        for command in ["status", "version", "doctor"] {
            let outcome = harness.run([command] + format, context: context)
            acmExpect(outcome.exit == .ok, "private-path \(command) succeeds")
            privateOutput(outcome, command + (json ? " JSON" : " human"))
        }
        let defaultBackup = home.appendingPathComponent("visualizer-history-2026-09-21.visualizerbackup")
        let defaultSaved = harness.run(["backups", "create"] + format, context: context)
        acmExpect(defaultSaved.exit == .ok && FileManager.default.fileExists(atPath: defaultBackup.path),
                  "default backup is saved in the injected private cwd")
        privateOutput(defaultSaved, "default backup success")
        try! FileManager.default.removeItem(at: defaultBackup)
        let name = "saved-\(json).visualizerbackup"
        let saved = harness.run(["backups", "create", "--to", home.appendingPathComponent(name).path] + format, context: context)
        acmExpect(saved.exit == .ok && FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path),
                  "backup really arrives at the private absolute destination")
        privateOutput(saved, "backup success")
        for destination in [home.appendingPathComponent(name).path, home.appendingPathComponent("missing/").path + "/"] {
            let failed = harness.run(["backups", "create", "--to", destination] + format, context: context)
            acmExpect(failed.exit != .ok, "backup failure is exercised")
            privateOutput(failed, "backup failure")
        }
        let moveFailed = harness.run(["backups", "create", "--to", home.appendingPathComponent(String(repeating: "x", count: 260)).path] + format, context: context)
        acmExpect(moveFailed.exit == .failed, "a filesystem move failure is exercised")
        privateOutput(moveFailed, "backup move failure")
        let missing = harness.run(["backups", "import", home.appendingPathComponent("missing.visualizerbackup").path] + format, context: context)
        acmExpect(missing.exit == .notFound, "missing import fails")
        privateOutput(missing, "backup import failure")
    }
}

private func testCLIBackupTransferIsSafe() {
    let harness = ACMHarness()
    defer { harness.close() }
    let staged = "visualizer-history-2026-09-21.\(UsageLedgerBackup.fileExtension)"

    // A forged path outside a staging folder is refused and left alone.
    let elsewhere = harness.base.appendingPathComponent("elsewhere", isDirectory: true)
    acmExpect(mkdir(elsewhere.path, 0o700) == 0, "a folder outside staging")
    let victim = elsewhere.appendingPathComponent(staged)
    acmExpect(FileManager.default.createFile(atPath: victim.path, contents: Data("mine".utf8)), "a file the app must not name")
    let forged = VisualizerBackupTransfer.collect(BackupStagedResult(stagedPath: victim.path, fileName: staged, sizeBytes: 4),
                                                  destination: harness.output.path, stagingRoot: harness.staging,
                                                  currentDirectory: harness.workingFolder)
    if case .failure(let failure) = forged {
        acmExpect(failure.code == "staged_file_refused" && failure.exit == .refused, "a forged staged path is refused")
    } else {
        acmExpect(false, "a forged staged path must never be moved")
    }
    acmExpect(FileManager.default.fileExists(atPath: victim.path), "and the named file is untouched")

    func stage(mode: mode_t = 0o700) -> (folder: URL, file: URL) {
        let folder = harness.staging.appendingPathComponent(BackupStagedResult.stagingPrefix + UUID().uuidString)
        acmExpect(mkdir(folder.path, 0o700) == 0 && chmod(folder.path, mode) == 0, "a staging folder")
        let file = folder.appendingPathComponent(staged)
        acmExpect(FileManager.default.createFile(atPath: file.path, contents: Data("hello".utf8)), "a staged file")
        return (folder, file)
    }

    let loose = stage(mode: 0o755)
    if case .success = VisualizerBackupTransfer.collect(BackupStagedResult(stagedPath: loose.file.path, fileName: staged, sizeBytes: 5),
                                                        destination: nil, stagingRoot: harness.staging,
                                                        currentDirectory: harness.workingFolder) {
        acmExpect(false, "a staging folder others can read is refused")
    }
    acmExpect(FileManager.default.fileExists(atPath: loose.file.path), "and not deleted")
    try? FileManager.default.removeItem(at: loose.folder)

    let badName = stage()
    if case .success = VisualizerBackupTransfer.collect(BackupStagedResult(stagedPath: badName.file.path, fileName: "../escape.visualizerbackup",
                                                                           sizeBytes: 5),
                                                        destination: nil, stagingRoot: harness.staging,
                                                        currentDirectory: harness.workingFolder) {
        acmExpect(false, "a file name with a path is refused")
    }
    acmExpect(!FileManager.default.fileExists(atPath: badName.folder.path), "a confirmed staging folder is removed even on refusal")

    let existing = harness.output.appendingPathComponent(staged)
    acmExpect(FileManager.default.createFile(atPath: existing.path, contents: Data("old".utf8)), "an existing destination")
    let clash = stage()
    if case .failure(let failure) = VisualizerBackupTransfer.collect(BackupStagedResult(stagedPath: clash.file.path, fileName: staged, sizeBytes: 5),
                                                                     destination: harness.output.path, stagingRoot: harness.staging,
                                                                     currentDirectory: harness.workingFolder) {
        acmExpect(failure.code == "destination_exists" && failure.exit == .refused, "an existing file is never overwritten")
    } else {
        acmExpect(false, "an existing destination must be refused")
    }
    acmExpect((try? sourceText(contentsOf: existing, encoding: .utf8)) == "old", "the existing file keeps its bytes")
    acmExpect(!FileManager.default.fileExists(atPath: clash.folder.path), "the staging folder is removed after a failed move")
    try? FileManager.default.removeItem(at: existing)

    let good = stage()
    let target = harness.output.appendingPathComponent("renamed.\(UsageLedgerBackup.fileExtension)")
    if case .success(let saved) = VisualizerBackupTransfer.collect(BackupStagedResult(stagedPath: good.file.path, fileName: staged, sizeBytes: 5),
                                                                   destination: target.path, stagingRoot: harness.staging,
                                                                   currentDirectory: harness.workingFolder, homeDirectory: harness.base) {
        acmExpect(saved.path == "~/out/" + target.lastPathComponent && saved.sizeBytes == 5, "a file destination is used as given")
    } else {
        acmExpect(false, "a proper staged backup is moved")
    }
    acmExpect((try? sourceText(contentsOf: target, encoding: .utf8)) == "hello" && !FileManager.default.fileExists(atPath: good.folder.path),
              "the backup arrives and its staging folder is gone")

    if case .failure(let failure) = VisualizerBackupTransfer.stageImport("missing.visualizerbackup", stagingRoot: harness.staging,
                                                                         currentDirectory: harness.workingFolder) {
        acmExpect(failure.code == "backup_not_found" && failure.exit == .notFound, "importing a missing file exits 6")
    } else {
        acmExpect(false, "a missing import file is refused")
    }
    let source = harness.workingFolder.appendingPathComponent("laptop.\(UsageLedgerBackup.fileExtension)")
    acmExpect(FileManager.default.createFile(atPath: source.path, contents: Data("laptop".utf8)), "an import source")
    harness.router.reset()
    let imported = harness.run(["backups", "import", source.path])
    acmExpect(imported.exit == .ok, "backups import runs")
    let sent = harness.router.calls.first?.args["file"] as? String ?? ""
    acmExpect(sent.contains("/" + BackupImportResult.stagingPrefix) && sent.hasSuffix(source.lastPathComponent),
              "the app is given the private staged copy, not the original path (got \(sent))")
    acmExpect(!FileManager.default.fileExists(atPath: sent), "and the staged copy is deleted afterwards")
    acmExpect(FileManager.default.fileExists(atPath: source.path), "the original is untouched")
    let stoppedImport = VisualizerCLI.run(["backups", "import", source.path, "--socket", harness.missingSocket], context: harness.context())
    acmExpect(stoppedImport.exit == .unavailable, "importing without the app exits 3")
    acmExpect(((try? FileManager.default.contentsOfDirectory(atPath: harness.staging.path)) ?? ["?"]).isEmpty,
              "and leaves no staging folder behind")
}

/// The CLI never reaches the app's storage: source, not discipline. Only
/// VisualizerCLILocal.swift may touch files or start a process, and even it
/// never names the app's data folder, settings, ledger or Keychain.
private func testCLISourceStaysOffAppStorage() {
    let alwaysForbidden = ["UserDefaults", "Keychain", "SecItem", "sqlite3", "UsageLedgerStore", "UsageReportArchive",
                           "FleetSyncStore", "AccessKeyStore("]
    let strict = ["Sources/ClaudeVisualizerCore/VisualizerCLI.swift", "Sources/ClaudeVisualizerCore/VisualizerCLIParse.swift",
                  "Sources/ClaudeVisualizerCore/VisualizerCLIRender.swift", "Sources/ClaudeVisualizerCore/VisualizerCLIResults.swift",
                  "Sources/ClaudeVisualizerCore/ControlClient.swift"]
    // Documentation may describe a credential-status field without accessing
    // credential storage. Ignore only whole-line comments, never code lines.
    func executableLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
    acmExpect(!executableLines("    /// Keychain status only").contains("Keychain"),
              "credential-status documentation is not storage access")
    acmExpect(executableLines("    let value = Keychain.read() // denied").contains("Keychain"),
              "actual credential access stays visible to the boundary guard")
    for file in strict {
        let rawSource = acmSource(file)
        acmExpect(!rawSource.isEmpty, "\(file) exists")
        let source = executableLines(rawSource)
        for forbidden in alwaysForbidden + ["FileManager", "Process(", "Data(contentsOf"] {
            acmExpect(!source.contains(forbidden), "\(file) never reaches storage or a process: \(forbidden)")
        }
    }
    let local = acmSource("Sources/ClaudeVisualizerCore/VisualizerCLILocal.swift")
    acmExpect(!local.isEmpty, "VisualizerCLILocal.swift exists")
    for forbidden in alwaysForbidden + ["VisualizerPaths", "liveDirectory", "Application Support"] {
        acmExpect(!local.contains(forbidden), "the CLI's local helper never names app storage: \(forbidden)")
    }
}

// MARK: - Wave-1 review fixes

/// `usage` and `series` send the period they were given. `--to` is the last
/// period there; only `backups create --to` is a path the CLI keeps.
private func testCLIQueriesReachTheAppExactly() {
    let harness = ACMHarness()
    defer { harness.close() }
    let cases: [([String], [String: Any])] = [
        (["usage", "--grain", "day", "--from", "2026-09-01", "--to", "2026-09-07",
          "--source", "claude-code.transcript_usage.v1", "--group", "model", "--group", "harness"],
         ["grain": "day", "from": "2026-09-01", "to": "2026-09-07", "source": ["claude-code.transcript_usage.v1"],
          "group": ["model", "harness"]]),
        (["series", "--grain", "week", "--from", "2026-W36", "--to", "2026-W39", "--source", "a", "--group", "model"],
         ["grain": "week", "from": "2026-W36", "to": "2026-W39", "source": ["a"], "group": "model"]),
    ]
    for (words, expected) in cases {
        harness.router.reset()
        let outcome = harness.run(words + ["--json"])
        let calls = harness.router.calls
        acmExpect(outcome.exit == .ok || outcome.exit == .partial, "\(words[0]) runs (got \(outcome.exit))")
        acmExpect(calls.count == 1 && NSDictionary(dictionary: calls[0].args).isEqual(to: expected),
                  "\(words[0]) reaches the app with exactly its options, --to included (got \(calls.first?.args ?? [:]))")
    }
    harness.router.reset()
    let saved = harness.run(["backups", "create", "--to", harness.output.path])
    acmExpect(saved.exit == .ok && harness.router.calls.count == 1 && harness.router.calls[0].args.isEmpty,
              "backups create --to stays in the CLI")
}

/// A command that reads a key never repeats a word it refuses, and every
/// other refusal shows a typed value only when it cannot be a secret.
private func testCLINeverEchoesASecretItRefuses() {
    let harness = ACMHarness()
    defer { harness.close() }
    // Built from two pieces so this file never holds a provider-key prefix.
    let providerShaped = "s" + "k-THISISMYSECRETAPIKEY0123456789"
    let lowercaseProviderKey = "s" + "k-" + "0f3a9c1e5b7d2a4c" + "6e8f0a1b3c5d7e9f"
    let accessKey = "vz-abcdef-ghjkmn-pqrstv-wxyz01"
    func printed(_ outcome: VisualizerCLIOutcome) -> String { outcome.stdout + outcome.stderr }
    func leaks(_ text: String, _ secret: String) -> Bool {
        text.contains(secret) || text.contains(String(secret.dropFirst(3).prefix(10)))
    }

    let refusals: [([String], String, String)] = [
        (["providers", "key", "set", providerShaped], providerShaped, "invalid_value"),
        (["providers", "key", "set", accessKey], accessKey, "invalid_value"),
        (["providers", "key", "set", "deepseek", "-" + providerShaped], providerShaped, "unknown_option"),
        (["providers", "key", "set", "deepseek", "--" + providerShaped], providerShaped, "unknown_option"),
        (["peer", "key", "set", "-" + accessKey], accessKey, "unknown_option"),
        (["providers", "key", "remove", providerShaped, "--yes"], providerShaped, "invalid_value"),
        (["keys", "create", "phone", "--scope", accessKey], accessKey, "invalid_value"),
        (["keys", "create", "phone", "--scope=" + accessKey], accessKey, "invalid_value"),
        (["keys", "create", "phone", "--scope", providerShaped], providerShaped, "invalid_value"),
        (["keys", "create", "phone", "--scope", "dashboard", "--expires", accessKey], accessKey, "invalid_value"),
        (["settings", "set", "network.other-mac.lan-address", accessKey], accessKey, "invalid_value"),
        (["peer", "address", "--tailscale", providerShaped], providerShaped, "invalid_value"),
        (["settings", "get", providerShaped], providerShaped, "unknown_setting"),
        (["budgets", "set", "openrouter", providerShaped], providerShaped, "invalid_value"),
        (["history", "--weeks", providerShaped], providerShaped, "invalid_value"),
        (["status", "--" + providerShaped], providerShaped, "unknown_option"),
        (["status", "-" + providerShaped], providerShaped, "unknown_option"),
        // A pasted secret is never a key's name: it would be stored, listed
        // and logged in plain text.
        (["keys", "create", accessKey, "--scope", "dashboard"], accessKey, "invalid_name"),
        (["keys", "create", accessKey.uppercased(), "--scope", "dashboard"], accessKey.uppercased(), "invalid_name"),
        (["keys", "rename", "phone", accessKey], accessKey, "invalid_name"),
        (["keys", "rename", "phone", accessKey.replacingOccurrences(of: "-", with: "")],
         accessKey.replacingOccurrences(of: "-", with: ""), "invalid_name"),
        // R4 (wave 4): nor a provider key typed in lowercase, which the
        // name's own character rule lets through.
        (["keys", "create", lowercaseProviderKey, "--scope", "dashboard"], lowercaseProviderKey, "invalid_name"),
        (["keys", "rename", "phone", lowercaseProviderKey], lowercaseProviderKey, "invalid_name"),
    ]
    harness.router.reset()
    for (words, secret, code) in refusals {
        for json in [true, false] {
            let outcome = harness.run(words + (json ? ["--json"] : []))
            let error = acmJSON(outcome.stdout)?["error"] as? [String: Any]
            acmExpect(outcome.exit == .usage || outcome.exit == .notFound,
                      "\(words.prefix(3).joined(separator: " ")) … is refused (got \(outcome.exit))")
            if json { acmExpect(error?["code"] as? String == code, "\(words.prefix(3).joined(separator: " ")) … is \(code) (got \(error?["code"] ?? "nothing"))") }
            acmExpect(!leaks(printed(outcome), secret),
                      "\(words.prefix(3).joined(separator: " ")) … never repeats the refused value:\n\(printed(outcome))")
        }
    }
    // --from-file: the word after it may be the key itself, pasted in the
    // wrong place. A refusal never quotes the path, and still says what was
    // wrong with the file.
    let ordinaryName = "missing-key-file.txt"
    let fileRefusals: [([String], String, String, String)] = [
        (["providers", "key", "set", "deepseek", "--from-file", providerShaped], providerShaped, "file_not_found", "does not exist"),
        (["providers", "key", "set", "deepseek", "--from-file=" + providerShaped], providerShaped, "file_not_found", "does not exist"),
        (["peer", "key", "set", "--from-file=" + accessKey], accessKey, "file_not_found", "does not exist"),
        (["peer", "key", "set", "--from-file", accessKey], accessKey, "file_not_found", "does not exist"),
        (["providers", "key", "set", "openrouter", "--from-file", ordinaryName], ordinaryName, "file_not_found", "does not exist"),
    ]
    func expectFileRefusal(_ words: [String], _ secret: String, _ code: String, _ says: String) {
        for json in [true, false] {
            let outcome = harness.run(words + ["--yes"] + (json ? ["--json"] : []), context: harness.context(stdin: "never-read\n"))
            let error = acmJSON(outcome.stdout)?["error"] as? [String: Any]
            if json { acmExpect(error?["code"] as? String == code, "\(words.prefix(3).joined(separator: " ")) --from-file … is \(code) (got \(error?["code"] ?? "nothing"))") }
            acmExpect(outcome.exit != .ok && !leaks(printed(outcome), secret),
                      "\(words.prefix(3).joined(separator: " ")) --from-file … never repeats the path it was given:\n\(printed(outcome))")
            acmExpect(printed(outcome).contains("the file given to --from-file \(says)")
                      || printed(outcome).contains("The file given to --from-file \(says)"),
                      "the refusal says what was wrong with the file:\n\(printed(outcome))")
        }
    }
    for (words, secret, code, says) in fileRefusals { expectFileRefusal(words, secret, code, says) }
    let folderNamedLikeAKey = harness.workingFolder.appendingPathComponent(providerShaped, isDirectory: true)
    acmExpect(mkdir(folderNamedLikeAKey.path, 0o700) == 0, "a folder with a key-shaped name")
    expectFileRefusal(["providers", "key", "set", "deepseek", "--from-file", providerShaped], providerShaped,
                      "secret_invalid", "is not a regular file")
    try? FileManager.default.removeItem(at: folderNamedLikeAKey)
    let unreadableName = "unreadable-key-file.txt"
    let unreadable = harness.workingFolder.appendingPathComponent(unreadableName)
    acmExpect(FileManager.default.createFile(atPath: unreadable.path, contents: Data("x\n".utf8),
                                             attributes: [.posixPermissions: 0o000]), "a file nobody may read")
    if getuid() != 0 {
        expectFileRefusal(["peer", "key", "set", "--from-file", unreadableName], unreadableName, "file_unreadable", "could not be read")
    }
    chmod(unreadable.path, 0o600)
    try? FileManager.default.removeItem(at: unreadable)

    // launch --app quotes its path only the way the CLI quotes any typed word.
    for app in [providerShaped, providerShaped + ".app", accessKey] {
        for json in [true, false] {
            let launched = VisualizerCLI.run(["launch", "--app", app, "--socket", harness.missingSocket] + (json ? ["--json"] : []),
                                             context: harness.context())
            acmExpect(launched.exit == .usage && !leaks(printed(launched), app.replacingOccurrences(of: ".app", with: "")),
                      "launch --app never repeats a key-shaped path:\n\(printed(launched))")
        }
    }
    acmExpect(harness.router.calls.isEmpty, "none of those reached the app")
    let scope = harness.run(["keys", "create", "phone", "--scope", accessKey])
    acmExpect(scope.stderr.contains("(an access key)") && scope.stderr.contains("dashboard"),
              "the refusal still says what was wrong and what is accepted: \(scope.stderr)")
    let provider = harness.run(["providers", "key", "set", providerShaped])
    acmExpect(provider.stderr.contains("deepseek or openrouter") && provider.stderr.contains("standard input"),
              "a key typed where the provider belongs is told where the key goes: \(provider.stderr)")
    let ordinary = harness.run(["keys", "create", "phone", "--scope", "admin"])
    acmExpect(ordinary.stderr.contains("\"admin\""), "an ordinary wrong value is still quoted")

    // The app's own answer may repeat a typed value; the CLI re-quotes it.
    harness.router.override("keys.revoke", .failure(.notFound("key_not_found", "No active key is named \"\(accessKey)\".")))
    for json in [true, false] {
        let revoke = harness.run(["keys", "revoke", accessKey, "--yes"] + (json ? ["--json"] : []))
        acmExpect(revoke.exit == .notFound && !leaks(printed(revoke), accessKey) && printed(revoke).contains("(an access key)"),
                  "an answer naming a key-shaped word never prints it: \(printed(revoke))")
    }
    harness.router.override("keys.revoke", nil)
    let named = harness.run(["keys", "create", accessKey, "--scope", "dashboard"])
    acmExpect(named.stderr.contains("cannot be an access key"), "a key-shaped name is refused with the reason: \(named.stderr)")

    // `keys revoke` is safe to repeat: the app answers ok, changed false.
    let revokedRow = KeyRow(name: "phone", scopes: ["dashboard"], state: "revoked", createdAt: acmT0, expiresAt: nil,
                            revokedAt: acmT0.addingTimeInterval(60), lastUsedAt: nil, lastNetwork: nil, lastListener: nil,
                            origin: "generated")
    harness.router.override("keys.revoke", .ok(KeyChangeResult(key: revokedRow, changed: false, note: "already revoked").json))
    let repeated = harness.run(["keys", "revoke", "phone", "--yes"])
    acmExpect(repeated.exit == .ok && repeated.stdout.contains("\"phone\" was already revoked. Nothing changed."),
              "a repeated revoke says nothing changed (got \(repeated.exit): \(repeated.stdout))")
    let repeatedJSON = harness.run(["keys", "revoke", "phone", "--yes", "--json"])
    let repeatedResult = acmJSON(repeatedJSON.stdout)?["result"] as? [String: Any]
    acmExpect(repeatedJSON.exit == .ok && repeatedResult?["changed"] as? Bool == false
              && repeatedResult?["note"] as? String == "already revoked", "and as JSON: changed false")
    harness.router.override("keys.revoke", nil)
    let stdinSecret = "provider-secret-fixture-echo"
    harness.router.override("providers.key.set", .failure(.refused("key_refused", "The key \(stdinSecret) was refused.",
                                                                    detail: ["key": stdinSecret])))
    for json in [true, false] {
        let echoed = harness.run(["providers", "key", "set", "deepseek", "--yes"] + (json ? ["--json"] : []),
                                 context: harness.context(stdin: stdinSecret + "\n"))
        acmExpect(echoed.exit == .refused && !printed(echoed).contains(stdinSecret) && printed(echoed).contains("(the key)"),
                  "a key read from standard input is never printed, even when the app repeats it: \(printed(echoed))")
    }
    harness.router.override("providers.key.set", nil)
}

/// The import copy is made of the backup's BYTES: a link (relative or
/// absolute) is followed once and the app gets a private regular file.
private func testCLIImportCopiesBytesNeverLinks() {
    let harness = ACMHarness()
    defer { harness.close() }
    let ext = UsageLedgerBackup.fileExtension
    let bytes = Data("dated-backup".utf8)
    let dated = harness.workingFolder.appendingPathComponent("Visualizer-usage-2026-09-30.\(ext)")
    acmExpect(FileManager.default.createFile(atPath: dated.path, contents: bytes), "a dated backup")
    let relative = harness.workingFolder.appendingPathComponent("latest.\(ext)")
    acmExpect(symlink(dated.lastPathComponent, relative.path) == 0, "a relative link to it")
    let absolute = harness.workingFolder.appendingPathComponent("absolute.\(ext)")
    acmExpect(symlink(dated.path, absolute.path) == 0, "an absolute link to it")

    let accepted: [(String, String)] = [("a relative link", relative.lastPathComponent), ("an absolute link", absolute.path),
                                        ("the file itself", dated.path)]
    for (label, typed) in accepted {
        guard case .success(let staged) = VisualizerBackupTransfer.stageImport(typed, stagingRoot: harness.staging,
                                                                               currentDirectory: harness.workingFolder) else {
            acmExpect(false, "\(label) is staged")
            return
        }
        var info = stat()
        acmExpect(lstat(staged.file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
                  && info.st_mode & 0o777 == 0o600 && info.st_uid == getuid(),
                  "\(label): the app gets a private regular file of its own, never a link")
        acmExpect(FileManager.default.contents(atPath: staged.file.path) == bytes, "\(label): holding the backup's bytes")
        acmExpect(staged.file.lastPathComponent == URL(fileURLWithPath: typed).lastPathComponent, "\(label): under the name typed")
        VisualizerBackupTransfer.removeStaging(staged.folder)
    }

    let folder = harness.workingFolder.appendingPathComponent("folder.\(ext)")
    acmExpect(mkdir(folder.path, 0o700) == 0, "a folder named like a backup")
    let folderLink = harness.workingFolder.appendingPathComponent("folder-link.\(ext)")
    acmExpect(symlink(folder.path, folderLink.path) == 0, "a link to the folder")
    let dangling = harness.workingFolder.appendingPathComponent("dangling.\(ext)")
    acmExpect(symlink("nowhere.\(ext)", dangling.path) == 0, "a link to nothing")
    let refused: [(String, String, String, VisualizerExit)] = [
        ("a folder", folder.path, "invalid_value", .usage),
        ("a link to a folder", folderLink.lastPathComponent, "invalid_value", .usage),
        ("a link to nothing", dangling.path, "backup_not_found", .notFound),
    ]
    for (label, typed, code, exit) in refused {
        if case .failure(let failure) = VisualizerBackupTransfer.stageImport(typed, stagingRoot: harness.staging,
                                                                             currentDirectory: harness.workingFolder) {
            acmExpect(failure.code == code && failure.exit == exit, "\(label) is refused as \(code) (got \(failure.code))")
        } else {
            acmExpect(false, "\(label) must not be staged")
        }
    }
    acmExpect(((try? FileManager.default.contentsOfDirectory(atPath: harness.staging.path)) ?? ["?"]).isEmpty,
              "no staging folder is left behind")
    acmExpect(FileManager.default.contents(atPath: dated.path) == bytes, "the original backup is untouched")

    harness.router.reset()
    let imported = harness.run(["backups", "import", relative.lastPathComponent])
    acmExpect(imported.exit == .ok && (harness.router.calls.first?.args["file"] as? String ?? "").hasSuffix("/latest.\(ext)"),
              "backups import through a link sends the app its private copy")
}

/// An import copy left by a CLI that was stopped (Ctrl-C) is removed before
/// the next import, once it is over an hour old. Nothing else is touched.
private func testCLIImportRemovesStaleCopies() {
    let harness = ACMHarness()
    defer { harness.close() }
    let prefix = BackupImportResult.stagingPrefix
    let longAgo = Date().addingTimeInterval(-(VisualizerBackupTransfer.staleImportAge + 600))
    func folder(_ name: String, in parent: URL? = nil, mode: mode_t = 0o700, old: Bool) -> URL {
        let url = (parent ?? harness.staging).appendingPathComponent(name, isDirectory: true)
        acmExpect(mkdir(url.path, 0o700) == 0, "the folder \(name) is created")
        acmExpect(FileManager.default.createFile(atPath: url.appendingPathComponent("copy.visualizerbackup").path,
                                                 contents: Data("usage".utf8)), "with a copy inside")
        acmExpect(chmod(url.path, mode) == 0, "and mode \(String(mode, radix: 8))")
        if old {
            acmExpect((try? FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: url.path)) != nil,
                      "dated over an hour ago")
        }
        return url
    }
    let stale = folder(prefix + UUID().uuidString, old: true)
    let fresh = folder(prefix + UUID().uuidString, old: false)
    let readable = folder(prefix + UUID().uuidString, mode: 0o755, old: true)
    let export = folder(BackupStagedResult.stagingPrefix + UUID().uuidString, old: true)
    let misnamed = folder(prefix + "not-a-uuid", old: true)
    let target = folder("elsewhere-" + UUID().uuidString, in: harness.base, old: true)
    let linked = harness.staging.appendingPathComponent(prefix + UUID().uuidString)
    acmExpect(symlink(target.path, linked.path) == 0, "a link named like an import copy")

    let source = harness.workingFolder.appendingPathComponent("laptop.\(UsageLedgerBackup.fileExtension)")
    acmExpect(FileManager.default.createFile(atPath: source.path, contents: Data("laptop".utf8)), "an import source")
    guard case .success(let staged) = VisualizerBackupTransfer.stageImport(source.lastPathComponent, stagingRoot: harness.staging,
                                                                           currentDirectory: harness.workingFolder) else {
        acmExpect(false, "the import is staged")
        return
    }
    VisualizerBackupTransfer.removeStaging(staged.folder)
    func present(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
    acmExpect(!present(stale), "an import copy over an hour old is removed before the next import")
    let kept: [(String, URL)] = [("a recent copy (an import may be running)", fresh), ("a folder others can read", readable),
                                 ("the app's export folder", export), ("a folder not named like a copy", misnamed),
                                 ("a link named like a copy", linked), ("the link's target", target)]
    for (label, url) in kept {
        acmExpect(present(url), "\(label) is left alone")
    }
    acmExpect((try? FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: fresh.path)) != nil,
              "the recent copy ages")
    acmExpect(VisualizerBackupTransfer.removeStaleImports(stagingRoot: harness.staging) == [fresh.lastPathComponent],
              "and is removed on a later run, the only one that qualifies")
    acmExpect(VisualizerBackupTransfer.removeStaleImports(stagingRoot: harness.staging,
                                                          now: longAgo.addingTimeInterval(60)).isEmpty,
              "nothing is removed before it is an hour old")
}

/// A clock that moves only when the CLI waits.
private final class ACMClock {
    var now: Date
    var timeouts: [TimeInterval] = []
    init(_ start: Date) { now = start }
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(max(0, seconds)) }
}

/// A starting app: it accepts the connection but answers too late, so each
/// try costs its whole timeout.
private final class ACMStartingApp: ControlTransport {
    let clock: ACMClock
    let timeout: TimeInterval
    init(clock: ACMClock, timeout: TimeInterval) {
        self.clock = clock
        self.timeout = timeout
    }
    func send(command: String, args: [String: Any]) -> ControlReply {
        clock.advance(timeout)
        return .failure(.unavailable(ControlClientError.timeout, "visualizer did not answer in time."))
    }
}

/// Answers every request with one fixed reply.
private final class ACMFixedReply: ControlTransport {
    let reply: ControlReply
    init(_ reply: ControlReply) { self.reply = reply }
    func send(command: String, args: [String: Any]) -> ControlReply { reply }
}

/// `launch --wait` waits 30 seconds in all, however long each try takes.
private func testCLILaunchWaitKeepsOneDeadline() {
    let harness = ACMHarness()
    defer { harness.close() }
    let ours = acmFakeApp(in: harness.base, identifier: VisualizerLaunchTarget.bundleIdentifier, version: "9.8.7")
    let clock = ACMClock(acmT0)
    let recorder = ACMRecorder()
    var context = harness.context(recorder: recorder)
    context.now = { clock.now }
    context.local.sleep = { clock.advance($0) }
    context.transport = { _, timeout in
        clock.timeouts.append(timeout)
        return ACMStartingApp(clock: clock, timeout: timeout)
    }
    let outcome = VisualizerCLI.run(["launch", "--wait", "--app", ours.path, "--socket", harness.missingSocket], context: context)
    let waited = clock.now.timeIntervalSince(acmT0)
    acmExpect(outcome.exit == .unavailable && outcome.stderr.contains("did not answer within 30 seconds"),
              "launch --wait gives up, exit 3 (got \(outcome.exit): \(outcome.stderr))")
    acmExpect(recorder.opened.count == 1, "the app is opened once")
    // One check before opening (5 s at most), then one 30-second deadline.
    acmExpect(waited <= VisualizerCLI.pingTimeout + VisualizerCLI.launchWaitSeconds + 0.001,
              "the wait ends at its deadline, however slowly each try fails (waited \(waited) seconds)")
    acmExpect(clock.timeouts.count >= 3 && clock.timeouts.allSatisfy { $0 > 0 && $0 <= VisualizerCLI.pingTimeout },
              "it keeps trying, each try bounded by the time left (\(clock.timeouts))")
}

/// `doctor` reports every area in every case: an answer it cannot read is
/// partial (exit 5), and when the app cannot be reached the CLI's own checks
/// still run.
private func testCLIDoctorAlwaysReportsEveryArea() {
    let harness = ACMHarness()
    defer { harness.close() }
    func checks(_ outcome: VisualizerCLIOutcome) -> [[String: Any]] {
        ((acmJSON(outcome.stdout)?["result"] as? [String: Any])?["checks"] as? [[String: Any]]) ?? []
    }
    func statuses(_ checks: [[String: Any]], area: String) -> [String] {
        checks.filter { $0["area"] as? String == area }.compactMap { $0["status"] as? String }
    }
    func check(_ checks: [[String: Any]], _ id: String) -> [String: Any]? {
        checks.first { $0["id"] as? String == id }
    }
    func areas(_ checks: [[String: Any]]) -> Set<String> { Set(checks.compactMap { $0["area"] as? String }) }

    let running = checks(harness.run(["doctor", "--json"]))
    acmExpect(check(running, "app.running")?["summary"] as? String == "visualizer 1.3.48 is running and answering.",
              "with the app running, the CLI's checks know which version answered")

    harness.router.override("app.doctor", .ok(["checks": "not a list"], partial: false))
    let unreadable = harness.run(["doctor", "--json"])
    let unreadableChecks = checks(unreadable)
    acmExpect(unreadable.exit == .partial && acmJSON(unreadable.stdout)?["partial"] as? Bool == true,
              "an app answer this CLI cannot read is partial, exit 5 (got \(unreadable.exit))")
    for area in VisualizerDoctor.appAreas {
        acmExpect(statuses(unreadableChecks, area: area) == ["unknown"], "the app's \(area) area says it is unknown")
    }
    acmExpect(areas(unreadableChecks) == Set(DoctorCheck.areas), "every area is still listed")
    let unreadableHuman = harness.run(["doctor"])
    acmExpect(unreadableHuman.exit == .partial && unreadableHuman.stdout.contains("could not read its keys check"),
              "a person reads why:\n\(unreadableHuman.stdout)")

    harness.router.override("app.doctor", .failure(.failed("doctor_failed", "The checks could not run.")))
    let failed = harness.run(["doctor", "--json"])
    let failedChecks = checks(failed)
    acmExpect(failed.exit == .failed && areas(failedChecks) == Set(DoctorCheck.areas)
              && VisualizerDoctor.appAreas.allSatisfy { statuses(failedChecks, area: $0) == ["unknown"] }
              && check(failedChecks, "tailscale.address") != nil,
              "an app that answers with an error still gets the CLI's checks and every area")
    harness.router.override("app.doctor", nil)

    // A socket in a folder others can write is never dialed: socket_denied.
    let shared = harness.base.appendingPathComponent("shared", isDirectory: true)
    acmExpect(mkdir(shared.path, 0o700) == 0 && chmod(shared.path, 0o777) == 0, "a folder others can write")
    let deniedSocket = shared.appendingPathComponent(ControlChannel.socketFileName).path
    let denied = VisualizerCLI.run(["doctor", "--json", "--socket", deniedSocket], context: harness.context())
    let deniedEnvelope = acmJSON(denied.stdout)
    let deniedChecks = checks(denied)
    acmExpect(denied.exit == .unavailable
              && (deniedEnvelope?["error"] as? [String: Any])?["code"] as? String == ControlClientError.socketDenied,
              "socket_denied keeps its code and exit 3")
    acmExpect(areas(deniedChecks) == Set(DoctorCheck.areas)
              && ["tailscale.address", "firewall.incoming", "cli.location", "gatekeeper.open"].allSatisfy { check(deniedChecks, $0) != nil },
              "and still prints the CLI's own checks for every area (got \(areas(deniedChecks).sorted()))")
    acmExpect(check(deniedChecks, "app.running")?["status"] as? String == "action_needed"
              && (deniedEnvelope?["result"] as? [String: Any])?["appRunning"] == nil,
              "it says this command may not reach the app, and never claims whether it runs")
    let deniedHuman = VisualizerCLI.run(["doctor", "--socket", deniedSocket], context: harness.context())
    acmExpect(deniedHuman.stdout.contains("tailscale") && deniedHuman.stdout.contains("firewall")
              && deniedHuman.stderr.hasPrefix("visualizer: "), "a person sees the checks and the error line")

    var slow = harness.context()
    slow.transport = { _, _ in ACMFixedReply(.failure(.unavailable(ControlClientError.timeout, "visualizer did not answer within 180 seconds."))) }
    let timedOut = VisualizerCLI.run(["doctor", "--json", "--socket", harness.socketURL.path], context: slow)
    let timedOutChecks = checks(timedOut)
    acmExpect(timedOut.exit == .unavailable && areas(timedOutChecks) == Set(DoctorCheck.areas)
              && check(timedOutChecks, "app.running")?["status"] as? String == "warning"
              && check(timedOutChecks, "firewall.incoming") != nil,
              "a timeout still prints the CLI's checks, and says the app may be stuck")

    let version = VisualizerCLI.run(["version", "--socket", deniedSocket], context: harness.context())
    acmExpect(version.exit == .unavailable && version.stdout.hasPrefix("visualizer CLI ") && version.stderr.hasPrefix("visualizer: "),
              "version still names the CLI when the app cannot be reached (got \(version.stdout))")
}

/// `visualizer commands --json` is how an agent learns the tool. The one
/// command that prints a secret carries the private-file form beside its
/// example, and no other command claims to print one.
private func testCLICommandsDocumentCarriesTheSecretHandling() {
    let commands = VisualizerCLIRender.commandsDocument()["commands"] as? [[String: Any]] ?? []
    let create = commands.first { ($0["id"] as? String) == "keys.create" }
    acmExpect(create?["printsSecret"] as? Bool == true
              && (create?["secretHandling"] as? String) == AccessKeyHints.create(scope: "SCOPE", lead: "Agents and scripts"),
              "keys create's descriptor names the private-file form for agents")
    acmExpect(commands.filter { $0["printsSecret"] != nil }.count == 1,
              "only keys create is described as printing a secret")
    acmExpect(ControlWire.jsonData(VisualizerCLIRender.commandsDocument()) != nil, "the commands document stays valid JSON")
}
