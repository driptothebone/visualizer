import Foundation
import SQLite3
import ClaudeVisualizerCore

private func laneASQL(_ path: String, _ sql: String, write: Bool = false) throws -> [[String?]] {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else { throw NSError(domain: "laneA.open", code: 1) }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw NSError(domain: "SQL: " + sql + ": " + String(cString: sqlite3_errmsg(db)), code: 2) }
    defer { sqlite3_finalize(statement) }
    var rows: [[String?]] = []
    var code = sqlite3_step(statement)
    while code == SQLITE_ROW {
        rows.append((0..<sqlite3_column_count(statement)).map { sqlite3_column_text(statement, $0).map { String(cString: $0) } })
        code = sqlite3_step(statement)
    }
    guard code == SQLITE_DONE else { throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 3) }
    return rows
}

private func laneASnapshot(_ path: String) throws -> [String: Any] {
    let columns = ["total_tokens", "input_tokens", "cache_read_tokens", "cache_write_tokens", "output_tokens", "reasoning_tokens"]
    let sums = columns.map { "SUM(\($0)), COUNT(\($0))" }.joined(separator: ", ")
    let projects = try laneASQL(path, "SELECT name FROM pragma_table_info('usage_fact') WHERE name = 'project_id';")
    var result: [String: Any] = [
        "harness_counts": try laneASQL(path, "SELECT harness, COUNT(*) FROM usage_fact GROUP BY harness ORDER BY harness;"),
        "token_columns": columns,
        "per_installation_harness_sums_and_nonnull_counts": try laneASQL(path, "SELECT installation_id, harness, COUNT(*), \(sums) FROM usage_fact GROUP BY installation_id, harness ORDER BY installation_id, harness;"),
        "distinct_profiles": try laneASQL(path, "SELECT COUNT(DISTINCT profile_id) FROM usage_fact;"),
        "profiles_by_harness": try laneASQL(path, "SELECT harness, COUNT(DISTINCT profile_id) FROM usage_fact GROUP BY harness ORDER BY harness;")
    ]
    if !projects.isEmpty {
        result["distinct_projects"] = try laneASQL(path, "SELECT COUNT(DISTINCT lower(project_id)) FROM usage_fact;")
        result["gamma_projects"] = try laneASQL(path, "SELECT project_id, COUNT(*) FROM usage_fact WHERE lower(project_id) LIKE 'gamma%' GROUP BY project_id ORDER BY project_id;")
    } else {
        result["gamma_old_labels"] = try laneASQL(path, "SELECT profile_id, COUNT(*) FROM usage_fact WHERE lower(profile_id) LIKE 'gamma%' GROUP BY profile_id ORDER BY profile_id;")
    }
    return result
}

/// Explicit read-only source -> private temporary COPY -> real Swift migrations.
/// Historical v4 facts contain only basenames, not Git provenance. Optional
/// --known-git-project is an explicit verified repository-name seed, not a guess.
func runLaneA143MigrationCopy(_ source: String) {
    do {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/lane-a-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("copy.db").path
        try FileManager.default.copyItem(atPath: source, toPath: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target)
        for (index, arg) in CommandLine.arguments.enumerated() where arg == "--known-git-project" && index + 1 < CommandLine.arguments.count {
            UsageProjectResolver.shared.registerGitProject(CommandLine.arguments[index + 1])
        }
        let before = try laneASnapshot(target)
        let store = try UsageLedgerStore(path: target)
        store.close()
        let after = try laneASnapshot(target)
        if let keep = CommandLine.arguments.firstIndex(of: "--keep-copy"), keep + 1 < CommandLine.arguments.count {
            try? FileManager.default.removeItem(atPath: CommandLine.arguments[keep + 1])
            try FileManager.default.copyItem(atPath: target, toPath: CommandLine.arguments[keep + 1])
        }
        let key = "per_installation_harness_sums_and_nonnull_counts"
        let unchanged = (before[key] as? [[String?]]) == (after[key] as? [[String?]])
        let output: [String: Any] = ["before": before, "after": after, "tokens_and_fact_counts_identical": unchanged,
                                   "verified_git_name_seeds": UsageProjectResolver.shared.gitProjectNames]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .prettyPrinted])
        print(String(decoding: data, as: UTF8.self))
        if !unchanged { exit(1) }
    } catch { fputs("FAIL lane-a migration: \(error)\n", stderr); exit(1) }
}

func runLaneA143Tests() {
    var assertions = 0
    func check(_ value: Bool, _ message: String) {
        assertions += 1
        if !value { fputs("FAIL lane-a: \(message)\n", stderr); exit(1) }
    }
    do {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/lane-a-143-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let repo = root.appendingPathComponent("gamma")
        let git = repo.appendingPathComponent(".git")
        let wt = root.appendingPathComponent("worktrees/GAMMA-task")
        try fm.createDirectory(at: git.appendingPathComponent("worktrees/task"), withIntermediateDirectories: true)
        try fm.createDirectory(at: wt, withIntermediateDirectories: true)
        try "gitdir: \(git.path)/worktrees/task\n".write(to: wt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "../..\n".write(to: git.appendingPathComponent("worktrees/task/commondir"), atomically: true, encoding: .utf8)
        // An origin keeps this a project wherever the checkout under test lives:
        // a repository inside a tool's data folder counts only with one (#205).
        try "[remote \"origin\"]\n\turl = https://forge.example/acme/gamma.git\n".write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        let resolver = UsageProjectResolver(searchBoundary: root)
        check(resolver.projectID(forWorkingDirectory: repo.path) == "gamma", "main repo name")
        check(resolver.projectID(forWorkingDirectory: wt.path) == "gamma", "worktree follows commondir")
        check(resolver.projectID(forWorkingDirectory: root.appendingPathComponent("gamma-landing-2026-10-09").path) == nil, "missing checkout without recorded root is unknown")
        check(resolver.projectID(forWorkingDirectory: root.appendingPathComponent("unrelated-task").path) == nil, "unrelated suffix not guessed")
        check(resolver.projectID(forWorkingDirectory: root.appendingPathComponent("worktrees/unknown-task").path) == nil, "worktree names are not repository evidence")
        let nongit = root.appendingPathComponent("gamma-notgit")
        try fm.createDirectory(at: nongit, withIntermediateDirectories: true)
        check(resolver.projectID(forWorkingDirectory: nongit.path) == nil, "non-Git folder is not a project")
        check(resolver.projectID(forWorkingDirectory: nil) == nil, "missing path remains unknown")
        check(resolver.projectID(forWorkingDirectory: "/private/tmp/no-longer-there") == nil, "temporary non-repository folder is unknown")
        _ = UsageProjectResolver.shared.projectID(forWorkingDirectory: repo.path)

        func fact(_ id: String, harness: UsageHarness, provider: String = "openai", profile: String? = nil, project: String? = "gamma") -> UsageLedgerFact {
            .init(installationID: "remote-install", measurementSource: CLILedgerMeasurementSource.codexCLI,
                  sourceEventID: id, sourceRevision: 0, harness: harness, profileID: profile, projectID: project,
                  parentSessionID: id == "child" ? "parent" : nil, childSessionID: id,
                  provider: provider, model: "gpt-6.1-sol", billingClass: .subscriptionIncluded,
                  quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-10-26",
                  counts: .init(totalTokens: 11, inputTokens: 7, outputTokens: 4), sourceAtMs: Int64(AccountingCalendar.date(fromDayKey: "2026-10-26")!.timeIntervalSince1970 * 1000), observedAtMs: Int64(AccountingCalendar.date(fromDayKey: "2026-10-26")!.timeIntervalSince1970 * 1000))
        }
        let oldBucket = CLILedgerBucketKey(dayKey: "2026-10-26", model: "gpt-6.1-sol", label: "gamma-task")
        let gitBucket = CLILedgerBucketKey(dayKey: "2026-10-26", model: "gpt-6.1-sol", label: "gamma-task", projectID: "gamma")
        check(oldBucket == gitBucket && Set([oldBucket, gitBucket]).count == 1, "project enrichment cannot split a shipped transcript bucket")
        check(CLILedgerPlanner.eventID(lane: .codexCLI, installationID: "remote-install", parentSessionID: nil, sessionID: "session", key: oldBucket)
              == CLILedgerPlanner.eventID(lane: .codexCLI, installationID: "remote-install", parentSessionID: nil, sessionID: "session", key: gitBucket), "Git attribution never rekeys a transcript source event")
        let old = fact("old", harness: .codexCLI, profile: "old-folder", project: nil)
        check(old.profileID == nil && old.projectID == "old-folder", "old non-Hermes profile becomes project")
        var enriched = old; enriched.projectID = "gamma"
        check(enriched.contentDigest == old.contentDigest, "project enrichment cannot alter measurement identity")
        let hermes = fact("parent", harness: .hermes, provider: "openai-codex", profile: "alpha")
        let child = fact("child", harness: .codexCLI, project: "GAMMA")
        let remotePath = root.appendingPathComponent("remote.db").path
        let remote = try UsageLedgerStore(path: remotePath)
        defer { remote.close() }
        try remote.registerInstallation(installationID: "remote-install", machineID: "remote-machine", createdAtMs: 0)
        _ = try remote.apply(facts: [hermes, child])
        let groups = try remote.query(.init(grain: .day, periodFrom: "2026-10-26", periodTo: "2026-10-26", measurementSources: [CLILedgerMeasurementSource.codexCLI]), grouping: [.provider], limit: 10)
        check(groups.aggregates.count == 1 && groups.aggregates[0].groupKey == ["openai"] && groups.aggregates[0].counters.totalTokens == 22, "provider merge preserves both tools' totals")
        let projects = try remote.query(.init(grain: .day, periodFrom: "2026-10-26", periodTo: "2026-10-26", measurementSources: [CLILedgerMeasurementSource.codexCLI]), grouping: [.project], limit: 10)
        check(projects.aggregates.count == 1 && projects.aggregates[0].groupKey == ["gamma"], "case-insensitive GAMMA grouping")
        let providerFilter = try remote.query(.init(grain: .day, periodFrom: "2026-10-26", periodTo: "2026-10-26", measurementSources: [CLILedgerMeasurementSource.codexCLI], provider: "openai"), grouping: [], limit: 10)
        check(providerFilter.aggregates[0].counters.totalTokens == 22, "provider filter includes both vendor aliases")
        check(hermes.provider == "openai-codex", "stored provider remains raw")

        let off = try PeerUsageExchange.encode(.init(installationID: "remote-install", machineID: "remote-machine", machineName: nil, ledgerSchema: UsageLedgerStore.currentSchemaVersion, facts: [hermes, child]))
        let on = try PeerUsageExchange.encode(.init(installationID: "remote-install", machineID: "remote-machine", machineName: nil, ledgerSchema: UsageLedgerStore.currentSchemaVersion, facts: [hermes, child], shareNames: true))
        let wireOff = String(decoding: try PeerUsageExchange.inflateForTesting(off, limit: PeerUsageExchange.maximumDocumentBytes), as: UTF8.self)
        let wireOn = String(decoding: try PeerUsageExchange.inflateForTesting(on, limit: PeerUsageExchange.maximumDocumentBytes), as: UTF8.self)
        check(!wireOff.contains("profileName") && !wireOff.contains("projectName") && !wireOff.contains("gamma"), "sharing default is private")
        check(wireOn.contains("profileName") && wireOn.contains("projectName") && !wireOn.contains("remote-install") && !wireOn.contains("remote-machine"), "only labels opt in; identities stay opaque")
        let decodedOff = try PeerUsageExchange.decode(off)
        let decodedOn = try PeerUsageExchange.decode(on)
        check(decodedOff.facts.map(\.sourceEventID) == decodedOn.facts.map(\.sourceEventID), "setting never changes event identity")
        check(decodedOff.facts.map(\.childSessionID) == decodedOn.facts.map(\.childSessionID), "setting never changes session identity")
        check(try PeerUsageExchange.projectedWire(on) == on, "wire projection preserves allowed names")
        for unsafe in ["/Users/owner", "a/b", "a\\b", "~/name", "bad\nname", String(repeating: "a", count: 101)] {
            check(PeerUsageExchange.safeName(unsafe) == nil, "unsafe name rejected")
        }
        let receiver = try UsageLedgerStore(path: root.appendingPathComponent("receiver.db").path)
        defer { receiver.close() }
        let privatePlan = try UsageLedgerMachineImport.plan(peerDocument: decodedOff, store: receiver, localMachineID: "local-machine")
        check(privatePlan.facts.first { $0.harness == .hermes }?.profileID == PeerUsageExchange.pseudonym("profile", "alpha"), "private profile retains stable opaque grouping identity")
        check(privatePlan.facts.allSatisfy { $0.projectID == "Other Mac project" }, "private projects are generic")
        let namedPlan = try UsageLedgerMachineImport.plan(peerDocument: decodedOn, store: receiver, localMachineID: "local-machine")
        check(namedPlan.facts.first { $0.harness == .hermes }?.profileID == "alpha", "shared profile uses real name")
        check(namedPlan.facts.first { $0.harness == .codexCLI }?.profileID == nil, "non-Hermes peer cannot create profiles")
        _ = try receiver.importMachinePlan(privatePlan, importedAtMs: 1, live: true)
        _ = try receiver.importMachinePlan(namedPlan, importedAtMs: 2, live: true)
        _ = try receiver.importMachinePlan(namedPlan, importedAtMs: 3, live: true)
        check(try laneASQL(root.appendingPathComponent("receiver.db").path, "SELECT COUNT(*), SUM(total_tokens) FROM usage_fact;") == [["2", "22"]], "peer rename and replay replace rather than double count")
        try receiver.registerInstallation(installationID: "local-install", machineID: "local-machine", createdAtMs: 0)
        var local = hermes
        local.installationID = "local-install"
        local.sourceEventID = "local-parent"
        _ = try receiver.apply(facts: [local])
        let acrossMacs = try receiver.query(.init(grain: .day, periodFrom: "2026-10-26", periodTo: "2026-10-26", measurementSources: [CLILedgerMeasurementSource.codexCLI]), grouping: [.project], limit: 10)
        check(acrossMacs.aggregates.count == 1 && acrossMacs.aggregates[0].groupKey == ["gamma"] && acrossMacs.aggregates[0].counters.totalTokens == 33, "local gamma and named peer GAMMA merge across installations")
        var oldWire = try JSONSerialization.jsonObject(with: PeerUsageExchange.inflateForTesting(off, limit: PeerUsageExchange.maximumDocumentBytes)) as! [String: Any]
        var oldFacts = oldWire["facts"] as! [[String: Any]]
        for index in oldFacts.indices where oldFacts[index]["harness"] as? String == "codexCLI" {
            oldFacts[index]["profile"] = oldFacts[index].removeValue(forKey: "project")
        }
        oldWire["facts"] = oldFacts
        let oldBody = try (JSONSerialization.data(withJSONObject: oldWire) as NSData).compressed(using: .zlib) as Data
        let oldPlan = try UsageLedgerMachineImport.plan(peerDocument: PeerUsageExchange.decode(oldBody), store: receiver, localMachineID: "local-machine")
        check(oldPlan.facts.first { $0.harness == .codexCLI }?.projectID == "Other Mac project" && oldPlan.facts.first { $0.harness == .codexCLI }?.profileID == nil, "old peer folder-profile becomes generic project, never a profile")
        check(!UsageReportDashboard.profileDisplayName(PeerUsageExchange.pseudonym("profile", "alpha")).contains("#"), "no private profile hash labels")

        let tree = UsageReportsPresentation.SessionTree(keys: ["parent", "child", "grandchild", "orphan", "a", "b"] + (0..<55).map { "root-\($0)" }, parents: ["child": "parent", "grandchild": "child", "orphan": "missing", "a": "b", "b": "a"])
        check(tree.page(0).count == 50 && tree.pageCount == 2, "sessions page at fifty roots")
        check(!tree.roots.contains("child") && tree.children["parent"] == ["child"], "delegated sessions fold under starter")
        let visible = (0..<tree.pageCount).flatMap { tree.visible(page: $0, expanded: ["parent", "child", "missing", "a", "b"]) }
        check(Set(visible.map(\.key)).count == 62, "cycles and missing parents do not lose sessions")
        let legacyPath = root.appendingPathComponent("legacy.db").path
        let legacy = try UsageLedgerStore(path: legacyPath)
        try legacy.registerInstallation(installationID: "remote-install", machineID: "remote-machine", createdAtMs: 0)
        _ = try legacy.apply(facts: [old, hermes])
        legacy.close()
        // Recreate the shipped v4 attribution shape without editing its migration.
        // A v4 ledger never had C2's derived schema. Leaving modern triggers
        // behind while dropping project_id creates an impossible fixture.
        for row in try laneASQL(legacyPath, "SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'rollup_*'") {
            if let name = row[0] { _ = try laneASQL(legacyPath, "DROP TRIGGER \(name);") }
        }
        for row in try laneASQL(legacyPath, "SELECT name FROM sqlite_master WHERE type='table' AND (name GLOB 'usage_day_*' OR name IN ('rollup_state','usage_week_state','usage_rollup_attribution'))") {
            if let name = row[0] { _ = try laneASQL(legacyPath, "DROP TABLE \(name);") }
        }
        _ = try laneASQL(legacyPath, "DROP INDEX IF EXISTS usage_fact_attribution_session;")
        for table in ["usage_fact", "usage_money"] {
            for operation in ["insert", "update", "delete"] {
                _ = try laneASQL(legacyPath, "DROP TRIGGER weekly_\(table)_\(operation);")
            }
        }
        for operation in ["insert", "update", "delete"] {
            _ = try laneASQL(legacyPath, "DROP TRIGGER weekly_metadata_\(operation);")
        }
        for table in ["weekly_dirty", "weekly_state", "weekly_contribution", "weekly_running"] {
            _ = try laneASQL(legacyPath, "DROP TABLE \(table);")
        }
        _ = try laneASQL(legacyPath, "UPDATE usage_fact SET profile_id = 'gamma-landing-2026-10-09' WHERE harness = 'codexCLI';")
        _ = try laneASQL(legacyPath, "DROP INDEX usage_fact_project;")
        _ = try laneASQL(legacyPath, "ALTER TABLE usage_fact DROP COLUMN project_id;")
        _ = try laneASQL(legacyPath, "PRAGMA user_version = 4;")
        _ = try laneASQL(legacyPath, "UPDATE ledger_metadata SET value = '4' WHERE key = 'schema_version';")
        let prior = try laneASnapshot(legacyPath)
        let migrated = try UsageLedgerStore(path: legacyPath)
        defer { migrated.close() }
        let after = try laneASnapshot(legacyPath)
        check((prior["per_installation_harness_sums_and_nonnull_counts"] as? [[String?]]) == (after["per_installation_harness_sums_and_nonnull_counts"] as? [[String?]]), "v4 migration preserves every token column and fact count")
        check(try laneASQL(legacyPath, "SELECT profile_id, project_id FROM usage_fact WHERE harness = 'codexCLI';") == [[nil, "gamma-landing-2026-10-09"]], "v5 preserves recorded legacy label without guessing repository by prefix")
        check(try migrated.apply(facts: [enriched]).outcomes == [.noOp], "same-revision replay after migration is a no-op")
        var revision = enriched
        revision.sourceRevision = 1
        revision.counts = .init(totalTokens: 22, inputTokens: 14, outputTokens: 8)
        check(try migrated.apply(facts: [revision]).outcomes == [.replaced], "higher source revision supersedes migrated fact")
        check(try laneASQL(legacyPath, "SELECT COUNT(*), SUM(total_tokens) FROM usage_fact;") == [["2", "33"]], "revision replacement never doubles measurements")
        check(SettingsCatalog.all.first { $0.id == "peer.share-names" }?.defaultValue == .bool(false), "new owner setting defaults off")
        print("Lane A 1.4.3: \(assertions) assertions passed; 0 failed")
    } catch { fputs("FAIL lane-a: \(error)\n", stderr); exit(1) }
}
