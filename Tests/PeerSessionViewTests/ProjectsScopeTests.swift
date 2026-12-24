import XCTest
import SQLite3
import ClaudeVisualizerCore

final class ProjectsScopeTests: XCTestCase {
    func testArchiveRoundTripHidesOnlyProfileRows() throws {
        let defaults = isolatedDefaults("archive")
        try UsageProfileArchive.setArchived("Builder", archived: true, defaults: defaults)
        XCTAssertEqual(UsageProfileArchive.load(defaults: defaults), ["builder"])
        XCTAssertEqual(UsageProfileArchive.visible(["builder", "tester"], archived: ["builder"], includeArchived: false), ["tester"])
        XCTAssertEqual(UsageProfileArchive.visible(["builder", "tester"], archived: ["builder"], includeArchived: true), ["builder", "tester"])
        try UsageProfileArchive.setArchived("builder", archived: false, defaults: defaults)
        XCTAssertTrue(UsageProfileArchive.load(defaults: defaults).isEmpty)
        for action in ["archive", "unarchive", "list"] {
            XCTAssertEqual(VisualizerCommands.match(["profiles", action])?.spec.id, "profiles." + action)
        }
    }

    func testCLISubagentMetadataJoinsProfilesWithoutChangingFactProfiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-subagents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path); defer { store.close() }
        try store.registerInstallation(installationID: "local", machineID: "mac", createdAtMs: 0)
        let day = "2026-10-26", ms: Int64 = 1_793_000_000_000
        var facts: [UsageLedgerFact] = []
        for (harness, source, id) in [(UsageHarness.claudeCode, CLILedgerMeasurementSource.claudeCode, "cc-child"), (.codexCLI, CLILedgerMeasurementSource.codexCLI, "cx-child")] {
            facts.append(.init(installationID: "local", measurementSource: source, sourceEventID: id, sourceRevision: 0,
                harness: harness, parentSessionID: "parent", childSessionID: id, provider: "fixture", model: "fixture-model",
                billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: 100), money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1_000_000))], sourceAtMs: ms, observedAtMs: ms))
            try store.recordSessionAttribution(installationID: "local", profileID: "builder", sessionID: id, parentSessionID: "parent", harness: harness, startedAtMs: ms + Int64(facts.count))
        }
        _ = try store.apply(facts: facts)
        let details = try UsageReportDetailSource(ledgerPath: path, measurementSources: [CLILedgerMeasurementSource.claudeCode, CLILedgerMeasurementSource.codexCLI]).read(period: .day(day), scope: .both, includeBreakdowns: true)
        XCTAssertEqual(details.subagentsByProfile["builder"]?.count, 2)
        XCTAssertEqual(details.subagentsByProfile["builder"]?.map(\.totals.totalTokens), [100, 100])
        XCTAssertEqual(details.subagentsByProfile["builder"]?.map { UsageReportDashboard.apiPrice($0.totals).microUSD }, [1_000_000, 1_000_000])
        XCTAssertTrue(facts.allSatisfy { $0.profileID == nil })
    }

    /// #231: attribution metadata was read with a 1,000-row cap, so a ledger
    /// with more subagents showed an arbitrary (hash-ordered) subset.
    func testSubagentHistoryShowsEverySubagentPastTheOldThousandRowCap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-subagents-many-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path); defer { store.close() }
        try store.registerInstallation(installationID: "local", machineID: "mac", createdAtMs: 0)
        let day = "2026-10-26", ms: Int64 = 1_793_000_000_000, count = 1_205
        var facts: [UsageLedgerFact] = []
        for index in 0..<count {
            let id = "cc-child-\(index)"
            facts.append(.init(installationID: "local", measurementSource: CLILedgerMeasurementSource.claudeCode, sourceEventID: id, sourceRevision: 0,
                harness: .claudeCode, parentSessionID: "parent", childSessionID: id, provider: "fixture", model: "fixture-model",
                billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: 10), money: [], sourceAtMs: ms, observedAtMs: ms))
            try store.recordSessionAttribution(installationID: "local", profileID: "builder", sessionID: id, parentSessionID: "parent", harness: .claudeCode, startedAtMs: ms + Int64(index))
        }
        _ = try store.apply(facts: facts)
        XCTAssertEqual(try store.hermesAttributionMetadata().count, count)
        let details = try UsageReportDetailSource(ledgerPath: path, measurementSources: [CLILedgerMeasurementSource.claudeCode]).read(period: .day(day), scope: .both, includeBreakdowns: true)
        XCTAssertEqual(details.subagentsByProfile["builder"]?.count, count, "every subagent, not the first 1,000 by key")
        XCTAssertEqual(details.subagentsByProfile["builder"]?.reduce(0) { $0 + $1.totals.totalTokens }, count * 10)
    }

    /// #231 review: a month with more sub-agent groups than the report's row
    /// limit (5,359 vs 2,000 on the Mini) is read per profile, ordinary
    /// sessions included; a profile past the read limit is marked a lower bound.
    func testHermesSubagentHistoryPastTheReportRowLimitIsReadPerProfile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-subagents-many-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path); defer { store.close() }
        try store.registerInstallation(installationID: "local", machineID: "mac", createdAtMs: 0)
        let source = HermesLedgerMeasurementSource.sessionModelUsage
        let day = "2026-10-26", ms: Int64 = 1_793_000_000_000, perProfile = 70
        var facts: [UsageLedgerFact] = []
        for profile in ["alpha", "beta", "gamma"] {
            for index in 0..<40 {
                let id = "\(profile)-a-ordinary-\(index)"
                facts.append(UsageLedgerFact(installationID: "local", measurementSource: source, sourceEventID: id, sourceRevision: 0,
                    harness: .hermes, profileID: profile, projectID: nil, parentSessionID: nil,
                    childSessionID: id, provider: "openai", model: "gpt-6.1-sol", billingClass: .subscriptionIncluded,
                    quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: 1_000), sourceAtMs: ms, observedAtMs: ms))
            }
            for index in 0..<perProfile {
                let id = "\(profile)-child-\(index)"
                facts.append(UsageLedgerFact(installationID: "local", measurementSource: source, sourceEventID: id, sourceRevision: 0,
                    harness: .hermes, profileID: profile, projectID: nil, parentSessionID: "\(profile)-parent",
                    childSessionID: id, provider: "openai", model: index % 2 == 0 ? "gpt-6.1-sol" : "gpt-6.2-sol", billingClass: .subscriptionIncluded,
                    quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: 10), sourceAtMs: ms, observedAtMs: ms))
                try store.recordSessionAttribution(installationID: "local", profileID: profile, sessionID: id, parentSessionID: "\(profile)-parent", harness: .hermes, startedAtMs: ms + Int64(index))
            }
        }
        _ = try store.apply(facts: facts)
        let details = try UsageReportDetailSource(ledgerPath: path, measurementSources: [source], maximumRows: 60)
            .read(period: .day(day), scope: .both, includeBreakdowns: true)
        for profile in ["alpha", "beta", "gamma"] {
            XCTAssertEqual(details.subagentsByProfile[profile]?.count, perProfile, "\(profile): every subagent past the 60-row query limit")
            XCTAssertEqual(details.subagentsByProfile[profile]?.reduce(0) { $0 + $1.totals.totalTokens }, perProfile * 10)
        }

        XCTAssertTrue(details.subagentHistoryIncompleteProfiles.isEmpty, "all read: nothing marked incomplete")

        // A profile past the per-profile read limit (115 groups vs 112) is
        // marked incomplete, so its count shows as a lower bound; the others
        // stay complete.
        _ = try store.apply(facts: (0..<5).map { index in
            let id = "alpha-b-extra-\(index)"
            return UsageLedgerFact(installationID: "local", measurementSource: source, sourceEventID: id, sourceRevision: 0,
                harness: .hermes, profileID: "alpha", projectID: nil, parentSessionID: nil,
                childSessionID: id, provider: "openai", model: "gpt-6.1-sol", billingClass: .subscriptionIncluded,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: 1), sourceAtMs: ms, observedAtMs: ms)
        })
        let capped = try UsageReportDetailSource(ledgerPath: path, measurementSources: [source], maximumRows: 60, subagentGroupLimit: 112)
            .read(period: .day(day), scope: .both, includeBreakdowns: true)
        XCTAssertEqual(capped.subagentHistoryIncompleteProfiles, ["alpha"], "only the profile past the limit is a lower bound")
        XCTAssertEqual(capped.subagentsByProfile["beta"]?.count, perProfile)
        XCTAssertLessThanOrEqual(capped.subagentsByProfile["alpha"]?.count ?? 0, perProfile)
    }

    func testSessionDatesAndEarlierPartLabels() {
        let date = Date(timeIntervalSince1970: 1_788_819_780)
        let zone = TimeZone(secondsFromGMT: 0)!
        let expected = UsageReportDashboard.startLabel(date, timeZone: zone)
        let label = UsageReportDashboard.datedSessionLabel(.init(title: "Fixture task", subtitle: "Builder"), sourceAtMs: Int64(date.timeIntervalSince1970 * 1000), timeZone: zone)
        XCTAssertTrue(label.subtitle?.contains(expected) == true)
        XCTAssertEqual(UsageReportDashboard.earlierPartLabel(label: label, sourceAtMs: nil, timeZone: zone), "Earlier part · " + expected)
        XCTAssertEqual(UsageReportDashboard.datedSessionLabel(label, sourceAtMs: nil, timeZone: zone), label)
        XCTAssertEqual(UsageReportDashboard.earlierPartLabel(label: nil, sourceAtMs: nil, timeZone: zone), "Earlier part · Date unavailable")
    }

    func testSchema6CleanupExcludesUnverifiedOldFolderLabelsWithoutChangingTotals() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-upgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "local", machineID: "mac", createdAtMs: 0)
        _ = try store.apply(facts: [.init(installationID: "local", measurementSource: CLILedgerMeasurementSource.codexCLI,
            sourceEventID: "old", sourceRevision: 0, harness: .codexCLI, projectID: "ordinary-folder", childSessionID: "old-session",
            provider: "openai", model: "fixture", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
            periodGrain: .day, dayKey: "2026-10-26", counts: .init(totalTokens: 101), sourceAtMs: 1_793_000_000_000, observedAtMs: 1_793_000_000_000)])
        let filter = UsageLedgerFilter(periodFrom: "2026-10-26", periodTo: "2026-10-26", measurementSources: [CLILedgerMeasurementSource.codexCLI])
        let baseline = try store.query(filter, grouping: [], limit: 1).aggregates
        store.close()
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM ledger_metadata WHERE key = 'git_only_project_cutoff_v1';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        for _ in 0..<2 {
            let upgraded = try UsageLedgerStore(path: path); defer { upgraded.close() }
            XCTAssertEqual(try upgraded.query(filter, grouping: [], limit: 1).aggregates, baseline)
            XCTAssertEqual(try upgraded.query(filter, grouping: [.project], limit: 10).aggregates.first?.groupKey[0],
                           UsageProjectAssignments.noProjectPrefix)
            XCTAssertEqual(UsageLedgerStore.currentSchemaVersion, 8)
        }
    }

    func testGroupsRoundTripAndAssignmentLifecycle() throws {
        let defaults = isolatedDefaults("projects")
        let prefs = UsageProjectPreferences(defaults: defaults)
        try prefs.createGroup("sample-suite", repositories: ["visualizer", "voice-hub"])
        try prefs.assign("builder", to: "sample-suite", knownRepositories: ["visualizer", "voice-hub"])
        try prefs.addRepository("snippet-bar", to: "sample-suite", knownRepositories: ["snippet-bar"])
        XCTAssertEqual(prefs.groups["sample-suite"], ["snippet-bar", "visualizer", "voice-hub"])
        try prefs.renameGroup("sample-suite", to: "suite")
        XCTAssertEqual(UsageProjectAssignments.load(defaults: defaults)["builder"], "suite")
        try prefs.removeRepository("voice-hub", from: "suite")
        XCTAssertThrowsError(try prefs.assign("builder", to: "notes", knownRepositories: ["visualizer"]))
        XCTAssertThrowsError(try prefs.createGroup("/private/path"))
        try prefs.deleteGroup("suite")
        XCTAssertNil(UsageProjectAssignments.load(defaults: defaults)["builder"])
        XCTAssertTrue(UsageProjectPreferences(defaults: defaults).groups.isEmpty)

    }

    /// 1.5.2 owner report: creating a group named like a repository showed
    /// "UsageLedgerError error 0". Every project-editing refusal must reach the
    /// Settings field (it shows `localizedDescription`) as a readable reason.
    func testProjectEditingRefusalsShowReadableReasons() throws {
        let defaults = isolatedDefaults("projects-refusals")
        let prefs = UsageProjectPreferences(defaults: defaults)
        // Group names no other test can have registered as a repository: the
        // resolver's repository names are shared by every test in the process.
        let unique = UUID().uuidString.prefix(8).lowercased()
        let suite = "suite-\(unique)", other = "other-\(unique)"
        try prefs.createGroup(suite)
        try prefs.createGroup(other)
        func reason(_ operation: () throws -> Void) -> String {
            do { try operation(); return "" } catch { return error.localizedDescription }
        }
        let refusals = [
            reason { try prefs.createGroup("/private/path") },
            reason { try prefs.createGroup(suite.uppercased()) },
            reason { try prefs.renameGroup("missing", to: "x") },
            reason { try prefs.renameGroup(suite, to: other) },
            reason { try prefs.addRepository("unknown", to: suite, knownRepositories: []) },
            reason { try prefs.removeRepository("x", from: "missing") },
            reason { try prefs.assign("builder", to: "notes", knownRepositories: []) },
            reason { try UsageProfileArchive.setArchived("../x", archived: true, defaults: defaults) },
        ]
        for text in refusals {
            XCTAssertFalse(text.isEmpty, "operation should have been refused")
            XCTAssertFalse(text.contains("error 0"), "bare Foundation text: \(text)")
            XCTAssertFalse(text.contains("UsageLedgerError"), "type name leaked: \(text)")
        }
        XCTAssertEqual(refusals[1], "A group named '\(suite.uppercased())' already exists.")
        XCTAssertEqual(UsageLedgerError.invalidArgument("'fun' is already a repository name. Pick another group name.").localizedDescription,
                       "'fun' is already a repository name. Pick another group name.")
        XCTAssertEqual(UsageLedgerError.notOpen.localizedDescription, UsageLedgerError.notOpen.description)
        // Renaming a group to its own name (case change) stays allowed.
        try prefs.renameGroup(suite, to: suite.capitalized)
        XCTAssertNotNil(prefs.groups[suite.capitalized])
    }

    func testGroupCommandsArePublicAndTyped() {
        for action in ["create", "rename", "add", "remove", "delete", "list"] {
            let match = VisualizerCommands.match(["projects", "group", action])
            XCTAssertEqual(match?.spec.id, "projects.group." + action)
            XCTAssertNotNil(match.flatMap { VisualizerCLIResults.appResultType(for: $0.spec.id) })
        }
    }

    func testEstimatedSessionSplitUsesOnlyToolPathsAndKeepsTotals() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("split-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("repo-a"), b = root.appendingPathComponent("repo-b")
        func git(_ args: [String]) throws {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git"); process.arguments = args
            process.standardOutput = Pipe(); process.standardError = Pipe(); try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        for repo in [a, b] {
            try git(["init", repo.path])
            try git(["-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "fixture"])
        }
        let worktree = root.appendingPathComponent("agent-a9a9")
        try git(["-C", b.path, "worktree", "add", "--detach", worktree.path])
        let dbPath = root.appendingPathComponent("state.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1) }
        }
        try sql("CREATE TABLE sessions(id TEXT, source TEXT, parent_session_id TEXT, started_at REAL, cwd TEXT); CREATE TABLE messages(session_id TEXT, tool_calls TEXT, content TEXT);")
        for (id, repos) in [("one", [a]), ("mixed", [a, b]), ("none", []), ("child", [worktree])] {
            try sql("INSERT INTO sessions VALUES ('\(id)', '\(id == "child" ? "subagent" : "telegram")', \(id == "child" ? "'mixed'" : "NULL"), 1793000000, NULL);")
            let calls = repos.map { ["function": ["name": "terminal", "arguments": "{\"workdir\":\"\($0.path)\",\"command\":\"true\"}"]] }
            let text = String(decoding: try JSONSerialization.data(withJSONObject: calls), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
            try sql("INSERT INTO messages VALUES ('\(id)', '\(text)', 'UNREAD MESSAGE TEXT');")
        }
        let store = try UsageLedgerStore(path: root.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        try store.registerInstallation(installationID: "local", machineID: "mac", createdAtMs: 0)
        let source = HermesLedgerMeasurementSource.sessionModelUsage
        let day = "2026-10-26"
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        let facts = ["one", "mixed", "none", "child"].map { id in
            UsageLedgerFact(installationID: "local", measurementSource: source, sourceEventID: id, sourceRevision: 0,
                harness: .hermes, profileID: "builder", projectID: nil, parentSessionID: id == "child" ? "mixed" : nil,
                childSessionID: id, provider: "openai", model: "gpt-6.1-sol", billingClass: .subscriptionIncluded,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: 100, inputTokens: 80, outputTokens: 20), sourceAtMs: ms, observedAtMs: ms)
        }
        _ = try store.apply(facts: facts)
        var filter = UsageLedgerFilter(periodFrom: day, periodTo: day, measurementSources: [source])
        filter.projectAssignments = ["builder": "suite"]
        filter.projectGroups = ["suite": ["repo-a", "repo-b"]]
        let before = try store.query(filter, grouping: [], limit: 1).aggregates
        try store.refreshHermesAttribution(databasePath: dbPath, profileID: "builder", installationID: "local")
        let after = try store.query(filter, grouping: [], limit: 1).aggregates
        XCTAssertEqual(before, after)
        let projects = try store.query(filter, grouping: [.project], limit: 20)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: projects.aggregates.map { ($0.groupKey[0]!, $0.counters.totalTokens!) }), ["suite": 300, "no-project:": 100])
        filter.projectID = "suite"; filter.projectMemberBreakdown = true
        let split = try store.query(filter, grouping: [.project], limit: 20)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: split.aggregates.map { ($0.groupKey[0]!, $0.counters.totalTokens!) }), ["repo-a": 150, "repo-b": 150])
        filter.projectMemberBreakdown = false; filter.projectID = "repo-b"
        XCTAssertEqual(try store.query(filter, grouping: [], limit: 1).aggregates.first?.counters.totalTokens, 150)
        let details = try UsageReportDetailSource(ledgerPath: root.appendingPathComponent("ledger.db").path, measurementSources: [source]).read(
            period: .day(day), scope: .both, includeBreakdowns: true, projectAssignments: ["builder": "suite"], projectGroups: ["suite": ["repo-a", "repo-b"]])
        XCTAssertEqual(details.projectMembers["suite"]?.map(\.tokens), [150, 150])
        XCTAssertEqual(details.projectMixedTokenShare["suite"] ?? -1, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(details.ownWorkByProfile["builder"]?.totalTokens, 100)
        XCTAssertEqual(details.subagentsByProfile["builder"]?.count, 1)
        XCTAssertEqual(details.subagentsByProfile["builder"]?.first?.totals.totalTokens, 100)
        XCTAssertEqual(details.subagentsByProfile["builder"]?.first?.models.first?.key, "gpt-6.1-sol")
        let encoded = try UsageHistoryDocument.build(store: store, measurementSources: [source], localMachineID: "mac", now: Date(timeIntervalSince1970: Double(ms) / 1000), projectAssignments: ["builder": "suite"], projectGroups: ["suite": ["repo-a", "repo-b"]])
        let analytics = try DesktopUsageAnalytics(data: encoded.json)
        let projectKey = try XCTUnwrap(analytics.filterOptions("project").first { $0.label == "repo-b" }?.key)
        // #170: a chosen Project/Profile is read when chosen, with the same settings.
        func chosen(_ selection: DesktopUsageAnalytics.Selection) throws -> Double {
            let at = Date(timeIntervalSince1970: Double(ms) / 1000)
            return try analytics.resolving(selection) { choice in
                try XCTUnwrap(UsageHistoryDocument.buildFiltered(store: store, measurementSources: [source], localMachineID: "mac", now: at,
                    tool: choice.tool, profile: choice.profile, project: choice.project,
                    projectAssignments: ["builder": "suite"], projectGroups: ["suite": ["repo-a", "repo-b"]])).json
            }.present(selection, now: at).rangeTotal
        }
        XCTAssertEqual(try chosen(.init(range: .all, metric: .tokens, project: projectKey)), 150)
        XCTAssertEqual(analytics.filterOptions("project").first?.label, "All projects")
        let profileKey = try XCTUnwrap(analytics.filterOptions("profile").dropFirst().first?.key)
        XCTAssertEqual(try chosen(.init(range: .all, metric: .tokens, tool: "hermes", profile: profileKey, project: projectKey)), 150)
        XCTAssertFalse(String(decoding: encoded.json, as: UTF8.self).contains(root.path))
        XCTAssertEqual(analytics.filterOptions("profile", archivedProfiles: ["builder"]).count, 1)
        XCTAssertEqual(analytics.filterOptions("profile", includeArchived: true, archivedProfiles: ["builder"]).count, 2)
        var archivedSelection = DesktopUsageAnalytics.Selection(range: .all, metric: .tokens)
        let allTokens = analytics.present(archivedSelection, now: Date(timeIntervalSince1970: Double(ms) / 1000)).rangeTotal
        archivedSelection.includeArchived = true
        XCTAssertEqual(analytics.present(archivedSelection, now: Date(timeIntervalSince1970: Double(ms) / 1000)).rangeTotal, allTokens)
        let metadata = try store.hermesAttributionMetadata()
        XCTAssertTrue(metadata.first { $0.sessionID == "child" }?.isSubagent == true)
        XCTAssertFalse(String(describing: metadata).contains(root.path))
    }

    func testOnlyGitRepositoriesBecomeProjects() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("projects-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plain = root.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let resolver = UsageProjectResolver(searchBoundary: root, homeDirectory: root, terminalHomes: [], temporaryRoots: [])
        XCTAssertNil(resolver.projectID(forWorkingDirectory: plain.path))
        XCTAssertNil(resolver.projectID(forWorkingDirectory: root.appendingPathComponent("worktrees/unknown-task").path))
        XCTAssertEqual(resolver.projectID(forRecordedRepositoryRoot: root.appendingPathComponent("recorded-repo").path), "recorded-repo")
    }

    func testGitWorktreesAndCaseFold() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("projects-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args; p.standardOutput = Pipe(); p.standardError = Pipe()
            try p.run(); p.waitUntilExit(); XCTAssertEqual(p.terminationStatus, 0)
        }
        let repo = root.appendingPathComponent("Notes-App")
        try git(["init", repo.path])
        try git(["-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "fixture"])
        let wt = root.appendingPathComponent("worktrees/agent-a9a9")
        try FileManager.default.createDirectory(at: wt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try git(["-C", repo.path, "worktree", "add", "--detach", wt.path])
        let resolver = UsageProjectResolver(searchBoundary: root, homeDirectory: root, terminalHomes: [], temporaryRoots: [])
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: wt.path), "Notes-App")
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: repo.appendingPathComponent("new/file.swift").path), "Notes-App")
        resolver.registerGitProject("notes-app")
        XCTAssertEqual(resolver.gitProjectNames, ["Notes-App"])
        let identity = resolver.repositoryIdentity(forWorkingDirectory: wt.path)
        XCTAssertNotNil(identity)
        XCTAssertEqual(identity?.commonDirectoryID, resolver.repositoryIdentity(forWorkingDirectory: repo.path)?.commonDirectoryID)
        let recorded = resolver.recordedRepositories
        try FileManager.default.removeItem(at: wt)
        let fresh = UsageProjectResolver(searchBoundary: root, homeDirectory: root, terminalHomes: [], temporaryRoots: [])
        fresh.restoreRecordedRepositories(recorded)
        XCTAssertEqual(fresh.projectID(forWorkingDirectory: wt.path), "Notes-App")
        XCTAssertFalse(String(describing: recorded).contains(root.path))
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: wt.path), "Notes-App")
    }

    /// #150: a ledger holding more than 1000 repository resolutions must not
    /// rewrite all of them on every ingest round. Each round opens a fresh
    /// store; it used to restore only the first 1000, so the shared resolver
    /// never matched and every apply rewrote every name and resolution.
    func testReopenedLedgerWithManyResolutionsDoesNotRewriteThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("projects-reconcile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("ledger.db").path
        let identity = try JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self,
            from: Data(#"{"commonDirectoryID":"git-common-150fixture","name":"fixture-150-repo"}"#.utf8))
        var identities: [String: UsageProjectResolver.RepositoryIdentity] = [:]
        for index in 0..<1_500 { identities[String(format: "git-path-150fixture%06d", index)] = identity }
        UsageProjectResolver.shared.restoreRecordedRepositories(identities)
        let ms: Int64 = 1_793_000_000_000
        func fact(_ id: String) -> UsageLedgerFact {
            .init(installationID: "local", measurementSource: CLILedgerMeasurementSource.claudeCode, sourceEventID: id, sourceRevision: 0,
                harness: .claudeCode, provider: "fixture", model: "fixture-model", billingClass: .subscriptionIncluded,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-10-26", counts: .init(totalTokens: 100),
                money: [], sourceAtMs: ms, observedAtMs: ms)
        }
        do {
            let store = try UsageLedgerStore(path: path); defer { store.close() }
            try store.registerInstallation(installationID: "local", machineID: "mac", createdAtMs: 0)
            _ = try store.apply(facts: [fact("first")])
        }
        func maxMetadataRowID() throws -> Int64 {
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
            defer { sqlite3_close(db) }
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT max(rowid), count(*) FROM ledger_metadata WHERE key LIKE 'git_resolution.%';", -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            XCTAssertGreaterThanOrEqual(sqlite3_column_int64(statement, 1), 1_500, "the first apply stores every resolution")
            return sqlite3_column_int64(statement, 0)
        }
        let before = try maxMetadataRowID()
        for round in 0..<2 {
            let store = try UsageLedgerStore(path: path); defer { store.close() }
            _ = try store.apply(facts: [fact("round-\(round)")])
        }
        XCTAssertEqual(try maxMetadataRowID(), before, "a reopened ledger rewrote its repository resolutions")
    }
}
