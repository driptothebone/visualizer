import ClaudeVisualizerCore
import Foundation
import SQLite3

// Issue #194: T3 Code runs Claude Code with its own Claude folder
// (`CLAUDE_CONFIG_DIR` under `~/.t3/userdata/providers`). Opened normally the
// app read only `~/.claude`, so that usage was never recorded; launched from a
// T3 Code shell it read only T3 Code's folder and could write its status line
// there. Behaviour is tested on Linux too
// (Tests/CollectorLinuxTests/T3ClaudeFolders194Tests.swift); this file runs the
// same Core rules on the Mac and checks the app is wired through them.
// Synthetic folders only.

private func t3194Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: T3 Code Claude folders (#194): \(message)\n", stderr)
        exit(1)
    }
}

private struct T3194Home {
    let root: URL
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    var conventional: URL { home.appendingPathComponent(".claude", isDirectory: true) }
    var providers: URL { home.appendingPathComponent(".t3/userdata/providers", isDirectory: true) }
    var t3Claude: URL { providers.appendingPathComponent("claude-instance", isDirectory: true) }
    var ledgerPath: String { root.appendingPathComponent("ledger.sqlite").path }

    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("visualizer-t3-194-\(UUID().uuidString)", isDirectory: true)
        // Private, as the ledger store requires of its folder.
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func makeClaudeFolder(_ url: URL) {
        try! FileManager.default.createDirectory(at: url.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: url.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    }

    func registry(environment: [String: String] = [:], overrides: [SourceRegistry.Kind: URL] = [:]) -> SourceRegistry {
        SourceRegistry(environment: environment, homeURL: home, overrides: overrides)
    }

    func roots(_ registry: SourceRegistry) -> [String] {
        registry.all(.claude).map { T3ProviderFolders.canonicalPath($0.root) }
    }

    func canonical(_ url: URL) -> String { T3ProviderFolders.canonicalPath(url) }

    @discardableResult
    func transcript(in claudeFolder: URL, session: String, outputs: [Int]) -> URL {
        let folder = claudeFolder.appendingPathComponent("projects/-srv-fixture-t3-194", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(session).jsonl")
        let lines = outputs.enumerated().map { index, output -> String in
            let object: [String: Any] = [
                "type": "assistant", "timestamp": "2026-12-01T10:0\(index):00.000Z", "cwd": "/srv/fixture/t3-194",
                "requestId": "req-\(session.suffix(4))-\(index)", "sessionId": session,
                "message": ["id": "msg-\(session.suffix(4))-\(index)", "model": "claude-sonnet-4-5",
                            "usage": ["input_tokens": 10, "output_tokens": output]],
            ]
            let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
        try! Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        return file
    }

    func store() -> UsageLedgerStore {
        let store = try! UsageLedgerStore(path: ledgerPath)
        _ = try! store.adoptLocalInstallation(proposedInstallationID: "inst-t3-194", machineID: "mac-194", createdAtMs: 1)
        return store
    }

    func outputTokens() -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(ledgerPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return -1 }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let text = "SELECT COALESCE(SUM(output_tokens), 0) FROM usage_fact WHERE harness = 'claudeCode';"
        guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, let statement else { return -1 }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(statement, 0))
    }
}

private func testT3194WhichFoldersAreRead() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    fixture.makeClaudeFolder(fixture.conventional)
    let plain = fixture.registry()
    t3194Expect(fixture.roots(plain) == [fixture.canonical(fixture.conventional)], "no T3 Code: ~/.claude only, as before")
    t3194Expect(plain.sources.map(\.id) == SourceRegistry(environment: [:], homeURL: fixture.home,
                                                         t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] }).sources.map(\.id),
                "no T3 Code: the same sources as before")

    fixture.makeClaudeFolder(fixture.t3Claude)
    let both = [fixture.canonical(fixture.conventional), fixture.canonical(fixture.t3Claude)]
    let normal = fixture.registry()
    t3194Expect(fixture.roots(normal) == both, "a normal launch reads ~/.claude and T3 Code's folder")
    t3194Expect(normal.primary(.claude).provenance == .conventional, "~/.claude stays primary")
    t3194Expect(normal.t3ClaudeSources.map(\.provenance) == [.t3Provider], "T3 Code's folder is marked as such")

    let inherited = fixture.registry(environment: ["CLAUDE_CONFIG_DIR": fixture.t3Claude.path])
    t3194Expect(fixture.canonical(inherited.primary(.claude).root) == fixture.canonical(fixture.conventional),
                "a T3 Code shell's CLAUDE_CONFIG_DIR does not replace ~/.claude")
    t3194Expect(fixture.roots(inherited) == both, "... and T3 Code's folder is read once")

    let own = fixture.home.appendingPathComponent("my-claude", isDirectory: true)
    fixture.makeClaudeFolder(own)
    let named = fixture.registry(environment: ["CLAUDE_CONFIG_DIR": own.path])
    t3194Expect(named.primary(.claude).provenance == .environment
                && fixture.roots(named) == [fixture.canonical(own), fixture.canonical(fixture.t3Claude)],
                "the user's own CLAUDE_CONFIG_DIR keeps its meaning; T3 Code's folder is added")

    let chosen = fixture.registry(overrides: [.claude: own])
    t3194Expect(chosen.primary(.claude).provenance == .userSetting
                && fixture.roots(chosen) == [fixture.canonical(own), fixture.canonical(fixture.t3Claude)],
                "an explicit setting stays primary; T3 Code's folder is added")
    t3194Expect(fixture.roots(fixture.registry(overrides: [.claude: fixture.t3Claude]))
                    == [fixture.canonical(fixture.t3Claude)],
                "a setting that names T3 Code's folder reads it once")
}

private func testT3194UsageCountsEachCallOnce() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    fixture.makeClaudeFolder(fixture.conventional)
    fixture.makeClaudeFolder(fixture.t3Claude)
    let main = "c1940000-0000-4000-8000-0000000000d1"
    let t3 = "c1940000-0000-4000-8000-0000000000d2"
    let shared = "c1940000-0000-4000-8000-0000000000d3"
    fixture.transcript(in: fixture.conventional, session: main, outputs: [5])
    let t3File = fixture.transcript(in: fixture.t3Claude, session: t3, outputs: [7])
    fixture.transcript(in: fixture.conventional, session: shared, outputs: [2, 3])
    fixture.transcript(in: fixture.t3Claude, session: shared, outputs: [2, 3])
    let store = fixture.store()
    defer { store.close() }
    // An earlier launch from a T3 Code shell read only T3 Code's folder and
    // kept read positions for its files.
    let inherited = CLILedgerImporter(configuration: .init(
        claudeProjectsRoot: fixture.t3Claude.appendingPathComponent("projects"), codexSessionsRoot: nil,
        installationID: "inst-t3-194"))
    _ = inherited.runRound(store: store, nowMs: 1_800_000_000_000)
    t3194Expect(fixture.outputTokens() == 12, "the earlier launch recorded T3 Code's two files (got \(fixture.outputTokens()))")
    // A normal launch now: the primary folder's new file only.
    let importer = CLILedgerImporter(configuration: .init(registry: fixture.registry(), installationID: "inst-t3-194"))
    _ = importer.runRound(store: store, nowMs: 1_800_000_001_000)
    t3194Expect(fixture.outputTokens() == 17, "both folders together, the shared transcript once (got \(fixture.outputTokens()))")
    _ = importer.runRound(store: store, nowMs: 1_800_000_002_000)
    t3194Expect(fixture.outputTokens() == 17, "a second round adds nothing")
    let handle = try! FileHandle(forWritingTo: t3File)
    handle.seekToEndOfFile()
    let more: [String: Any] = [
        "type": "assistant", "timestamp": "2026-12-01T10:09:00.000Z", "cwd": "/srv/fixture/t3-194",
        "requestId": "req-more", "sessionId": t3,
        "message": ["id": "msg-more", "model": "claude-sonnet-4-5", "usage": ["input_tokens": 1, "output_tokens": 4]],
    ]
    handle.write(try! JSONSerialization.data(withJSONObject: more, options: [.sortedKeys]))
    handle.write(Data("\n".utf8))
    try? handle.close()
    _ = importer.runRound(store: store, nowMs: 1_800_000_003_000)
    t3194Expect(fixture.outputTokens() == 21, "growth in T3 Code's file is read from its kept position (got \(fixture.outputTokens()))")
}

private func testT3194NeverWritesIntoT3CodesFolder() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    t3194Expect(HookProvisioningRules.mayWriteSettings(claudeFolder: fixture.conventional, home: fixture.home),
                "the status line may go into ~/.claude")
    t3194Expect(!HookProvisioningRules.mayWriteSettings(claudeFolder: fixture.t3Claude, home: fixture.home),
                "never into T3 Code's folder")
    fixture.makeClaudeFolder(fixture.t3Claude)
    try! FileManager.default.createSymbolicLink(at: fixture.conventional, withDestinationURL: fixture.t3Claude)
    t3194Expect(!HookProvisioningRules.mayWriteSettings(claudeFolder: fixture.conventional, home: fixture.home),
                "nor through a link into it")
}

private func testT3194AFolderThatAppearsLaterIsRead() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    fixture.makeClaudeFolder(fixture.conventional)
    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
    let clock = Clock()
    let home = fixture.home
    let cache = SourceRegistryCache(inputs: .init(overrides: { [:] }, environment: { [:] }, homeURL: { home },
                                                  now: { clock.now }))
    t3194Expect(cache.current().t3ClaudeSources.isEmpty, "none yet")
    fixture.makeClaudeFolder(fixture.t3Claude)
    clock.now = clock.now.addingTimeInterval(SourceRegistryCache.healthRefreshInterval)
    t3194Expect(cache.current().t3ClaudeSources.count == 1, "picked up at the next refresh, without a restart")
}

private func testT3194DoctorShowsACountNotAPath() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    fixture.makeClaudeFolder(fixture.conventional)
    fixture.makeClaudeFolder(fixture.t3Claude)
    let checks = AppControlDoctor.sourcesChecks(fixture.registry())
    t3194Expect(checks.map(\.id) == ["sources.claude", "sources.codex"], "one line per tool")
    let check = checks[0]
    t3194Expect(check.area == "sources" && check.summary.contains("1 T3 Code folder")
                && !check.summary.contains(fixture.root.path) && !check.summary.contains("claude-instance"),
                "doctor says how many T3 Code folders are read, never where (got \(check.summary))")
}

private func testT3194AnInheritedCodexHomeIsNeverPrimary() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    let fm = FileManager.default
    let codex = fixture.home.appendingPathComponent(".codex", isDirectory: true)
    let shadow = fixture.providers.appendingPathComponent("codex/work/shadow", isDirectory: true)
    try! fm.createDirectory(at: codex.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: shadow, withIntermediateDirectories: true)
    try! fm.createSymbolicLink(at: shadow.appendingPathComponent("sessions"),
                               withDestinationURL: codex.appendingPathComponent("sessions"))
    let linked = fixture.registry(environment: ["CODEX_HOME": shadow.path])
    t3194Expect(fixture.canonical(linked.primary(.codex).root) == fixture.canonical(codex)
                && linked.primary(.codex).provenance == .conventional,
                "a T3 Code shell's CODEX_HOME does not replace ~/.codex (nor its account)")
    t3194Expect(linked.all(.codex).count == 1, "a shadow home whose sessions link back adds no second listing")
    try! fm.removeItem(at: shadow.appendingPathComponent("sessions"))
    try! fm.createDirectory(at: shadow.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    let own = fixture.registry(environment: ["CODEX_HOME": shadow.path])
    t3194Expect(own.all(.codex).map { fixture.canonical($0.root) } == [fixture.canonical(codex), fixture.canonical(shadow)]
                && own.t3Sources(.codex).map(\.provenance) == [.t3Provider],
                "a shadow home with sessions of its own is read as an extra folder")
    let mine = fixture.home.appendingPathComponent("my-codex", isDirectory: true)
    t3194Expect(fixture.registry(environment: ["CODEX_HOME": mine.path]).primary(.codex).provenance == .environment,
                "the user's own CODEX_HOME keeps its meaning")
}

private func testT3194FoldersNamedInT3CodesSettings() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    let fm = FileManager.default
    fixture.makeClaudeFolder(fixture.conventional)
    let claudeWork = fixture.home.appendingPathComponent("claude-work", isDirectory: true)
    let codexWork = fixture.home.appendingPathComponent("codex-work", isDirectory: true)
    fixture.makeClaudeFolder(claudeWork)
    try! fm.createDirectory(at: codexWork.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    let settings = fixture.home.appendingPathComponent(".t3/userdata/settings.json")
    try! fm.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
    let object: [String: Any] = ["providerInstances": [
        "claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"],
                        "environment": [["name": "SYNTHETIC", "value": "synthetic-secret-value"]]],
        "codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work"]],
        "relative": ["driver": "claudeAgent", "config": ["homePath": "claude-work"]],
    ]]
    try! JSONSerialization.data(withJSONObject: object).write(to: settings)
    let sources = fixture.registry()
    t3194Expect(fixture.roots(sources) == [fixture.canonical(fixture.conventional), fixture.canonical(claudeWork)],
                "a Claude folder T3 Code's settings name is read with ~/.claude")
    t3194Expect(sources.t3Sources(.codex).map(\.id) == ["codex:t3:codex-work"], "so is a Codex one")
    t3194Expect(!sources.sources.map { "\($0.id) \($0.label)" }.joined().contains("synthetic-secret"),
                "nothing else from the settings is kept")
    try! fm.removeItem(at: settings)
    try! fm.createSymbolicLink(at: settings, withDestinationURL: fixture.root.appendingPathComponent("elsewhere.json"))
    t3194Expect(T3ProviderFolders.configured(settingsURL: settings, home: fixture.home) == .init(),
                "a settings file that is a link is not followed")
}

private func testT3194SettingsFoldersAreCheckedAtEachRefresh() {
    let fixture = T3194Home()
    defer { fixture.remove() }
    let fm = FileManager.default
    let settings = fixture.home.appendingPathComponent(".t3/userdata/settings.json")
    try! fm.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
    let object: [String: Any] = ["providerInstances": [
        "claude-env": ["driver": "claudeAgent", "environment": [
            ["name": "SYNTHETIC", "value": "synthetic-secret-value", "sensitive": false],
            ["name": "CLAUDE_CONFIG_DIR", "value": "~/claude-env", "sensitive": false]]],
        "claude-hidden": ["driver": "claudeAgent", "environment": [
            ["name": "CLAUDE_CONFIG_DIR", "value": "~/claude-env", "sensitive": true]]],
    ]]
    try! JSONSerialization.data(withJSONObject: object).write(to: settings)
    let declared = T3ProviderFolders.declared(settingsURL: settings, home: fixture.home)
    t3194Expect(declared.map(\.name) == ["claude-env"] && !"\(declared)".contains("synthetic-secret"),
                "an instance's own CLAUDE_CONFIG_DIR is read; a sensitive one and every other value are not")
    t3194Expect(T3ProviderFolders.configuredCached(home: fixture.home).claude.isEmpty, "not there yet")
    let folder = fixture.home.appendingPathComponent("claude-env", isDirectory: true)
    fixture.makeClaudeFolder(folder)
    t3194Expect(T3ProviderFolders.configuredCached(home: fixture.home).claude.map(\.name) == ["claude-env"],
                "a folder that appears later is read with the settings file unchanged")
    try! fm.removeItem(at: folder)
    t3194Expect(T3ProviderFolders.configuredCached(home: fixture.home).claude.isEmpty, "and one that goes is dropped")
}

private func testT3194CodexRowsAndTheAccount() {
    let roots = CodexSessionRoots(primary: "/h/.codex/sessions", additional: ["/h/work/sessions"], canonical: { $0 })
    t3194Expect(roots.feedsAccount("/h/.codex/sessions/2026/09/22/rollout-a.jsonl")
                && !roots.feedsAccount("/h/work/sessions/2026/09/22/rollout-a.jsonl"),
                "only the primary folder's rollouts feed the Codex limits and goals")
    let matcher = roots.openFileMatcher(listed: roots.all, realPath: { $0 == "/h/work/sessions" ? "/disk/work/sessions" : $0 })
    t3194Expect(matcher?.configuredPath(forOpenPath: "/disk/work/sessions/2026/09/22/rollout-b.jsonl")
                    == "/h/work/sessions/2026/09/22/rollout-b.jsonl",
                "an open rollout is matched on the real path and published in the configured spelling")
    t3194Expect(roots.openFileMatcher(listed: roots.all, realPath: { $0 == roots.primary ? nil : $0 }) == nil,
                "the primary folder unresolvable is unread, as before")
    let plain = CodexSessionRoots(primary: "/h/.codex/sessions", additional: [], canonical: { $0 })
    t3194Expect(plain.all == ["/h/.codex/sessions"], "without T3 Code's Codex folders: the primary folder alone")
}

private func testT3194OneListingRuleForBothScans() {
    t3194Expect(ClaudeSessionListing.merge(primary: nil, primaryIsMissing: { true }, additional: []) == nil,
                "without T3 Code's folders a missing primary folder is unread, as before")
    t3194Expect(ClaudeSessionListing.merge(primary: nil, primaryIsMissing: { true }, additional: [("/t3", ["1.json"])])
                    == .init(files: ["1.json"], fileHomes: ["1.json": "/t3"]),
                "with them, it is empty and T3 Code's sessions are still listed")
    t3194Expect(ClaudeSessionListing.merge(primary: ["1.json"], primaryIsMissing: { false },
                                           additional: [("/t3", ["1.json", "2.json"])])
                    == .init(files: ["1.json", "2.json"], fileHomes: ["2.json": "/t3"]),
                "a name is listed once")
    // Review 3: a name in two folders goes to the record that started last.
    let starts: [String: Date] = ["/t3": Date(timeIntervalSince1970: 9_000), "primary": Date(timeIntervalSince1970: 1_000)]
    t3194Expect(ClaudeSessionListing.merge(primary: ["41.json"], primaryIsMissing: { false }, additional: [("/t3", ["41.json"])],
                                           startedAt: { home, _ in starts[home ?? "primary"] })
                    == .init(files: ["41.json"], fileHomes: ["41.json": "/t3"]),
                "a stale primary record gives way to the live T3 Code record of the same pid")
    t3194Expect(ClaudeSessionListing.merge(primary: ["41.json"], primaryIsMissing: { false }, additional: [("/t3", ["41.json"])],
                                           startedAt: { _, _ in nil })
                    == .init(files: ["41.json"], fileHomes: [:]),
                "no readable start: the primary folder, as before")
}

private func testT3194AppIsWiredThroughTheRules() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let services = "visualizer/visualizer/ClaudeVisualizer/Services/"
    let resolver = source(services + "PathResolver.swift")
    t3194Expect(resolver.contains("SourceRegistry.current.t3ClaudeSources.map(\\.root.path)")
                && resolver.contains("jsonlPath(home: claudeHome(forSession: sessionId), cwd: cwd, sessionId: sessionId)"),
                "a transcript path is taken in the Claude folder its session was found in")
    let scanner = source(services + "SessionScanner.swift")
    t3194Expect(scanner.contains("let additionalHomes = PathResolver.additionalClaudeHomes")
                && scanner.contains("PathResolver.noteSessionHome(meta.sessionId, home: fileHome ?? PathResolver.claudeHome)")
                && scanner.contains("PathResolver.noteSessionHome(newSessionId, home: home)")
                && scanner.contains("let homes = PathResolver.claudeHomes"),
                "the full scan, rotation and bootstrap read T3 Code's folders")
    t3194Expect(scanner.contains("let listing = await claudeSessionListing()")
                && scanner.contains("guard let listing = await claudeSessionListing(authoritative: true) else { return }")
                && scanner.contains("let listing = ClaudeSessionListing.merge(primary: primary, primaryIsMissing: { primaryIsMissing }, additional: additional,")
                && scanner.contains("return self.sessionRecordStart(file, path: path)")
                && scanner.contains("if listing != nil { sessionCollisionRecords.keep(only: collidingPaths) }")
                && scanner.contains("for home in additionalHomes {"),
                "the one-second pass and the full scan list T3 Code's folders with one rule")
    t3194Expect(scanner.contains("guard let cached = sessionMetaCache[file], cached.path == path else { return nil }")
                && scanner.contains("CachedSessionMeta(meta: m, fileSize: fileSize, modDate: modDate, path: filePath)")
                && scanner.contains("let path = Self.sessionFilePath(file, home: additionalFiles[file])")
                && scanner.contains("let path = Self.sessionFilePath(file, home: sessionFileHomes[file])"),
                "a cached record from one folder never stands in for another folder's file of the same name")
    t3194Expect(scanner.contains("if case .record(let complete) = read { sessionCollisionRecords.update(path, with: complete) }")
                && scanner.contains("sessionCollisionRecords.update(filePath, with: m)")
                && scanner.contains("sessionCollisionRecords.lastGood(path) ?? cachedSessionMeta(file, path: path)?.meta"),
                "a newer record either scan read is kept for its own file while the name collides")
    t3194Expect(scanner.contains("if idsFromEarlierHomes.contains(sessionId) { continue }"),
                "a transcript in two folders counts once in the bootstrap")
    let tasks = source(services + "ClaudeTaskListReader.swift")
    t3194Expect(tasks.contains("PathResolver.claudeHome(forSession: sessionId)"), "the task list follows the session's folder")
    let quota = source(services + "QuotaCoordinator.swift")
    t3194Expect(quota.contains("$0.provenance != .t3Provider"), "quota never polls T3 Code's folders")
    let hook = source(services + "HookProvisioner.swift")
    t3194Expect(hook.contains("guard let claudeRoot = HookProvisioningRules.statusLineFolder(in: SourceRegistry.current) else {")
                && hook.contains("return .managedByAnotherApp")
                && hook.contains("let settingsPath = claudeRoot.appendingPathComponent(\"settings.json\").path")
                && !hook.contains("primary(.claude).root"),
                "the status line goes only to the folder the shared rule names, never one T3 Code manages")
    let router = source(services + "AppControlRouter.swift")
    t3194Expect(router.contains("checks += AppControlDoctor.sourcesChecks(SourceRegistry.current)"), "doctor reports the folders")
    t3194Expect(scanner.contains("let codexRoots = CodexSessionRoots(registry: SourceRegistry.current)")
                && scanner.contains("let feedsAccount = codexRoots.feedsAccount(jsonlPath)")
                && scanner.contains("if feedsAccount, let goal = codexGoals[sessionId] {")
                && scanner.contains("if feedsAccount {\n                quotaObservations.append(")
                && scanner.contains("guard !roots.additional.isEmpty else { return [roots.primary] }"),
                "Codex rows read T3 Code's folders; only the primary folder's feed the limits and goals")
    let codexScan = source(services + "CodexProviderScanService.swift")
    t3194Expect(codexScan.contains("roots.openFileMatcher(listed: listed, realPath:")
                && codexScan.contains("private func findRecentCodexJsonls(roots: CodexSessionRoots, listed: [String]) -> [String]?")
                && codexScan.contains("let roots = CodexSessionRoots(registry: registry)")
                && codexScan.contains("codexHome: registry.primary(.codex).root.path")
                && !codexScan.contains("codexHome: roots"),
                "the Codex scan matches every folder; the trusted install stays the primary folder's")
    let codexQuota = source("Sources/ClaudeVisualizerCore/HermesCodexQuotaReader.swift")
    t3194Expect(codexQuota.contains("registry.sources.filter { $0.kind != .claude && $0.provenance != .t3Provider }"),
                "Codex quota never reads a T3 Code folder's sign-in")
    let account = source(services + "AccountIdentityService.swift")
    t3194Expect(account.contains("SourceRegistry.current.primary(.claude).claudeIdentityURL!"),
                "account identity stays on the primary folder")
    // #209: the folder picker lives on each provider's page.
    let providers = source("visualizer/visualizer/ClaudeVisualizer/Views/ProviderSettingsView.swift")
    t3194Expect(providers.contains("canChoose: source.provenance != .t3Provider"), "no folder picker for T3 Code's own folders")
    // Review: a status-line capture counts for the primary account only when
    // its session ran in the primary folder, in both capture folders, decided
    // before the merge and before the history is saved.
    t3194Expect(scanner.contains("let ownership = ClaudeCaptureOwnership(registry: SourceRegistry.current)")
                && scanner.components(separatedBy: "ownership: ownership\n        )").count == 3,
                "both capture folders are read with the primary folder's ownership")
    t3194Expect(scanner.contains("saveQuotaHistory(QuotaHistoryCapture.local(limits, provider: provider, source: source,"),
                "the saved history uses the shared record rule")
    let claudeScan = source(services + "ClaudeProviderScanService.swift")
    t3194Expect(claudeScan.contains("guard let countedFiles = capturePoll.countedFilesIfChanged(")
                && claudeScan.contains("RateLimits.load(files: countedFiles,")
                && !claudeScan.contains("RateLimits.load(files: recentFiles"),
                "only the captures that count reach the merge; others changing is no change")
    let loader = source("visualizer/visualizer/ClaudeVisualizer/Models/RateLimits.swift")
    t3194Expect(loader.contains("ClaudeStatuslineRateLimits.load(files: files, clock: &clock, readingsCountFrom: readingsCountFrom)"),
                "the app's loader is the shared one the Linux tests cover")
}

func runT3ClaudeFolders194Tests() {
    testT3194WhichFoldersAreRead()
    testT3194UsageCountsEachCallOnce()
    testT3194NeverWritesIntoT3CodesFolder()
    testT3194AFolderThatAppearsLaterIsRead()
    testT3194DoctorShowsACountNotAPath()
    testT3194AnInheritedCodexHomeIsNeverPrimary()
    testT3194FoldersNamedInT3CodesSettings()
    testT3194OneListingRuleForBothScans()
    testT3194SettingsFoldersAreCheckedAtEachRefresh()
    testT3194CodexRowsAndTheAccount()
    testT3194AppIsWiredThroughTheRules()
}
