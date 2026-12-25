import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

final class ProjectAttribution205Tests: XCTestCase {
    private let day = "2026-11-15"
    private let noProject = UsageProjectAssignments.noProjectPrefix
    private let sources = CLILedgerMeasurementSource.all + [HermesLedgerMeasurementSource.sessionModelUsage]

    private func withLedger(_ body: (UsageLedgerStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = IsolatedDefaults("project-attribution-205")
        defer { defaults.remove() }
        try UsageLedgerRollupControl.$settings.withValue(.init(defaults.defaults)) {
            let store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path,
                                             selfHostedDefaults: defaults.defaults)
            defer { store.close() }
            _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "desk", createdAtMs: 0)
            try store.registerInstallation(installationID: "remote", machineID: "laptop", createdAtMs: 0)
            try body(store)
        }
    }

    private func fact(_ source: String, _ event: String, _ label: String?, _ tokens: Int64) -> UsageLedgerFact {
        let time = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970) * 1_000 + 15_000
        let tool: UsageHarness = source == sources[0] ? .claudeCode : source == sources[1] ? .codexCLI : .hermes
        return UsageLedgerFact(installationID: event.hasPrefix("peer-") ? "remote" : "local", measurementSource: source,
            sourceEventID: event, sourceRevision: 0, harness: tool, profileID: tool == .hermes ? "builder" : nil,
            projectID: label, childSessionID: event, provider: "fixture", model: "fixture",
            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: .init(totalTokens: tokens), sourceAtMs: time, observedAtMs: time)
    }

    private func projects(_ store: UsageLedgerStore, assignments: [String: String] = [:]) throws -> [String: Int64] {
        var filter = UsageLedgerFilter(periodFrom: day, periodTo: day, measurementSources: sources)
        filter.projectAssignments = assignments
        filter.projectGroups = [:]
        let query = try store.query(filter, grouping: [.project], limit: 100)
        let groups = Dictionary(uniqueKeysWithValues: query.aggregates.map {
            ($0.groupKey[0] ?? "<nil>", $0.counters.totalTokens ?? 0)
        })
        let section = UsageReportReadModelAssembler.section(from: query, dimension: .project)
        XCTAssertEqual(section.rows.filter { $0.label == "No project" }.count, groups[noProject] == nil ? 0 : 1)
        let total = try store.query(filter, grouping: [], limit: 1).aggregates.first?.counters.totalTokens
        XCTAssertEqual(total, groups.values.reduce(0, +))
        for (project, tokens) in groups {
            filter.projectID = project
            let result = try store.query(filter, grouping: [], limit: 1)
            XCTAssertEqual(result.aggregates.first?.counters.totalTokens, tokens, project)
        }
        return groups
    }

    private typealias Identity = UsageProjectResolver.RepositoryIdentity

    func testAssignmentAndArchiveValidateTheWholeSelectionBeforeChangingAnyProfile() throws {
        try IsolatedDefaults.with("project-selection-205") { defaults in
            let preferences = UsageProjectPreferences(defaults: defaults)
            let projects = ["Atlas"]
            try preferences.assign(["a", "b"], to: "Atlas", knownRepositories: projects)
            let saved = UsageProjectAssignments.load(defaults: defaults)
            XCTAssertEqual(saved, ["a": "Atlas", "b": "Atlas"])
            XCTAssertThrowsError(try preferences.assign(["a", "bad/path"], to: nil, knownRepositories: projects))
            XCTAssertThrowsError(try preferences.assign((1...256).map { "profile\($0)" }, to: "Atlas", knownRepositories: projects))
            XCTAssertEqual(UsageProjectAssignments.load(defaults: defaults), saved)
            try UsageProfileArchive.setArchived(["A", "b"], archived: true, defaults: defaults)
            XCTAssertThrowsError(try UsageProfileArchive.setArchived(["b", "bad/path"], archived: false, defaults: defaults))
            XCTAssertEqual(UsageProfileArchive.load(defaults: defaults), ["a", "b"])
            try preferences.createGroup("Release", repositories: ["Atlas-old", "Atlas", "Lab"])
            try preferences.removeRepository("Atlas", from: "Release", aliases: ["atlas-old": "Atlas"])
            XCTAssertEqual(preferences.groups["Release"], ["lab"])
        }
    }

    private func record(_ key: String, _ label: String, remote: String? = nil, seen: Int64 = 1) throws -> Identity {
        var identity = Identity(commonDirectoryID: key, name: label, ownCheckout: true, seenMs: seen)
        if let remote {
            identity.origin = try XCTUnwrap(GitProjectOrigin.parse("[remote \"origin\"]\n\turl = \(remote)\n"))
        }
        return identity
    }

    private func save(_ records: [Identity], to store: UsageLedgerStore) throws {
        try store.inTransaction {
            for item in records {
                try store.writeMetadata(key: "git_project." + item.name.lowercased(), value: item.name)
                try store.writeMetadata(key: "git_resolution.git-path-" + item.commonDirectoryID,
                                        value: String(decoding: JSONEncoder().encode(item), as: UTF8.self))
            }
            try store.reconcileProjectAliases()
        }
    }

    func testDifferentCheckoutNamesGroupByTheirVerifiedOriginWithoutRewritingFacts() throws {
        try withLedger { store in
            let left = try record("a", "Atlas-Old", remote: "https://forge.example/owner/Atlas.git")
            let right = try record("b", "Different-checkout", remote: "git@forge.example:owner/Atlas.git")
            XCTAssertEqual(left.origin, right.origin)
            let encoded = String(decoding: try JSONEncoder().encode(left), as: UTF8.self)
            for part in ["forge.example", "https", "owner", ".git"] { XCTAssertFalse(encoded.contains(part)) }
            // A name a tool recorded is no project before a walk confirms it.
            try store.writeMetadata(key: "git_project.atlas-old", value: left.name)
            try store.writeMetadata(key: "git_project.different-checkout", value: right.name)
            _ = try store.apply(facts: [
                fact(sources[0], "one", left.name, 11), fact(sources[1], "two", right.name, 13),
                fact(sources[0], "peer-import-v1:three", "Atlas", 19),
                fact(sources[2], "profile", nil, 29)
            ], cursor: nil)
            XCTAssertEqual(try projects(store), [noProject: 72])
            let old = try store.allFacts(installationID: "local", limit: 20)
            try UsageLiftFoldFixture.onStepClock {
                _ = try store.maintainRollups(now: AccountingCalendar.date(fromDayKey: "2026-11-20")!)
            }
            try save([left, right], to: store)
            XCTAssertEqual(try projects(store), ["atlas": 43, noProject: 29])
            XCTAssertEqual(try projects(store, assignments: ["builder": left.name]), ["atlas": 72])
            var filter = UsageLedgerFilter(periodFrom: day, periodTo: day, measurementSources: sources)
            filter.projectID = right.name
            XCTAssertEqual(try store.query(filter, grouping: [], limit: 1).aggregates.first?.counters.totalTokens, 43)
            let gate = try PeerUsageNameGate.confirmed(in: store, refused: [])
            XCTAssertEqual(gate.project(left.name), "Atlas")
            XCTAssertEqual(gate.project(right.name), "Atlas")
            XCTAssertNil(gate.project("Atlas"))
            XCTAssertNil(try PeerUsageNameGate.confirmed(in: store, refused: ["Atlas"]).project(left.name))
            XCTAssertNil(try PeerUsageNameGate.confirmed(in: store, refused: [left.name]).project(left.name))
            let menu = try store.projectSettingsInventory().projects
            XCTAssertTrue(menu.contains("Atlas"))
            XCTAssertFalse(menu.contains(left.name) || menu.contains(right.name))
            try UsageLiftFoldFixture.onStepClock {
                _ = try store.maintainRollups(now: AccountingCalendar.date(fromDayKey: "2026-11-20")!)
            }
            XCTAssertEqual(try projects(store), ["atlas": 43, noProject: 29])
            // New evidence that the remote names collide withdraws the aliases.
            try save([record("c", "Atlas-Fork", remote: "https://forge.example/another/Atlas.git")], to: store)
            // The other machine's "Atlas" is then no name this Mac can confirm.
            XCTAssertEqual(try projects(store), ["atlas-old": 11, "different-checkout": 13, noProject: 48])
            XCTAssertEqual(try store.allFacts(installationID: "local", limit: 20), old)
        }
    }

    func testGroupAllocationCountsClonesOnlyOnceAndFindsAnOlderAssignment() throws {
        try withLedger { store in
            let url = "https://forge.example/org/Compass.git"
            let left = try record("left", "Compass-A", remote: url)
            let right = try record("right", "Compass-B", remote: url)
            let other = try record("third", "Other")
            try save([left, right, other], to: store)
            _ = try store.apply(facts: [fact(sources[2], "edition", nil, 46)], cursor: nil)
            let attribute = UsageSessionAttribution(installationID: "local", profileID: "builder", sessionID: "edition",
                repositories: [left.name, right.name, other.name], isSubagent: false, parentSessionID: nil, startedAtMs: nil)
            try store.writeMetadata(key: "session_attribution.edition", value: String(decoding: JSONEncoder().encode(attribute), as: UTF8.self))
            var filter = UsageLedgerFilter(periodFrom: day, periodTo: day, measurementSources: sources)
            filter.projectAssignments = ["builder": "Group"]
            filter.projectGroups = ["Group": [left.name, right.name, other.name]]
            filter.projectMemberBreakdown = true
            for members in [[left.name, right.name, other.name], ["Compass", other.name], [right.name, "Other"]] {
                filter.projectGroups = ["Group": members]
                let rows = try store.query(filter, grouping: [.project], limit: 10).aggregates
                let amounts = Dictionary(uniqueKeysWithValues: rows.map { ($0.groupKey[0] ?? "", $0.counters.totalTokens ?? 0) })
                XCTAssertEqual(amounts, ["compass": 23, "other": 23])

                // Clicking one of the same choices in Analytics must apply
                // the identical allocation, including assignments made before
                // this repository's checkouts were folded together.
                var reader = UsageDrilldownReader(ledgerPath: store.path, measurementSources: sources)
                reader.projectAssignments = filter.projectAssignments
                reader.projectGroups = filter.projectGroups
                for (name, expected) in [("compass", 23), ("group", 46)] {
                    let request = DesktopUsageAnalytics.DrilldownRequest(
                        fromDay: day, toDay: day, accountingZone: "UTC", range: .all, includesWeeklyTotals: false,
                        dimension: nil, key: nil, label: name, machine: nil, machineLabel: nil, tool: nil, profile: nil,
                        project: ReadOnlyPseudonym.make("project", raw: name), model: nil)
                    let result = try reader.read(.analytics(request)).breakdown()
                    XCTAssertEqual(result.total.tokens, expected)
                    XCTAssertEqual(result.rows[.project]?.first?.key, name)
                    XCTAssertEqual(result.sessions.first?.amount.tokens, expected)
                }
            }
        }
    }

    func testPlainFoldersAndDistinctGitProjectsAreNeverJoinedBySpelling() throws {
        try withLedger { store in
            let root = try record("one", "Sample-Hub")
            try save([root], to: store)
            _ = try store.apply(facts: [
                fact(sources[0], "folder", "samplehub", 13), fact(sources[1], "known", root.name, 17)
            ], cursor: nil)
            XCTAssertEqual(try projects(store), ["sample-hub": 17, noProject: 13])
            // #205: a root a tool recorded under another spelling is no
            // evidence that the two are one project, however alike they read.
            try store.writeMetadata(key: "git_project.samplehub", value: "SampleHub")
            try store.reconcileProjectAliases()
            XCTAssertEqual(try projects(store), ["sample-hub": 17, noProject: 13])
            XCTAssertEqual(try store.projectAliases(), [:])
            XCTAssertNil(try PeerUsageNameGate.confirmed(in: store, refused: []).project("samplehub"))
            // Finding a second real repository lists it, and keeps the two distinct.
            try save([record("two", "SampleHub")], to: store)
            XCTAssertEqual(try projects(store), ["sample-hub": 17, "samplehub": 13])
        }
    }

    func testOriginUsesOnlyAnUnambiguousRemoteFromABoundedRegularConfig() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appendingPathComponent("config")
        let valid = "[remote \"other\"]\nurl = https://forge.example/org/Wrong\n[remote \"origin\"]\n  url = \"ssh://git@forge.example/org/Right.git\"\n"
        try valid.write(to: config, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitProjectOrigin.read(commonDirectory: folder)?.name, "Right")
        XCTAssertNil(GitProjectOrigin.parse(valid + valid))
        for bad in ["/local/path", "file:///local/path", "https://user:pass@forge.example/org/Thing",
                    "https://forge.example/org/Thing?x=y", "https://forge.example/org/Thing#fragment",
                    "https://forge.example/org/112233aabbccddeeff", "ssh://forge.example/org/.hidden",
                    "git@forge.example:org/../project.git", "https://forge.example/org/a%2fb"] {
            XCTAssertNil(GitProjectOrigin.parse("[remote \"origin\"]\nurl = " + bad))
        }
        let other = folder.appendingPathComponent("other")
        try FileManager.default.moveItem(at: config, to: other)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: other)
        XCTAssertNil(GitProjectOrigin.read(commonDirectory: folder))
        try FileManager.default.removeItem(at: config)
        try (valid + String(repeating: " ", count: GitProjectOrigin.maximumBytes)).write(to: config, atomically: true, encoding: .utf8)
        XCTAssertNil(GitProjectOrigin.read(commonDirectory: folder))
    }

    func testPreviouslyRecordedT3CheckoutRefreshesWithoutNewUsage() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = home.appendingPathComponent("Checkout")
        let git = repo.appendingPathComponent(".git")
        let file = home.appendingPathComponent(".t3/userdata/statev2.sqlite")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let old = UsageProjectResolver(searchBoundary: home, homeDirectory: home, terminalHomes: [])
        let identity = try XCTUnwrap(old.repositoryIdentity(forWorkingDirectory: repo.path))
        XCTAssertNil(identity.origin)
        let config = "[remote \"origin\"]\nurl = git@forge.example:owner/Rebranded.git\n"
        try config.write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &database), SQLITE_OK)
        let sql = "CREATE TABLE projection_projects(workspace_root TEXT); INSERT INTO projection_projects VALUES ('\(repo.path.replacingOccurrences(of: "'", with: "''"))');"
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        let resolver = UsageProjectResolver(searchBoundary: home, homeDirectory: home, terminalHomes: [])
        XCTAssertFalse(resolver.refreshRecordedCheckouts(now: 0))
        resolver.restoreRecordedRepositories(old.recordedRepositories)
        XCTAssertTrue(resolver.refreshRecordedCheckouts(now: 1))
        let refreshed = try XCTUnwrap(resolver.recordedRepositories.values.first)
        XCTAssertEqual(refreshed.origin?.name, "Rebranded")
        XCTAssertEqual(refreshed.name, "Checkout")
        XCTAssertEqual(refreshed.commonDirectoryID, identity.commonDirectoryID)
        XCTAssertFalse(resolver.refreshRecordedCheckouts(now: 2))
    }

    func testUnverifiedFoldersStayRepairableButDoNotBecomeProjects() throws {
        try withLedger { store in
            XCTAssertEqual(try store.metadataValue(forKey: "git_only_project_cutoff_v1"), "0")
            try store.recordRepositoriesForTesting(["Example-205"])
            _ = try store.apply(facts: [
                fact(sources[0], "a", "2026-11-12-a-dated-folder", 11),
                fact(sources[1], "b", "aabbccdd-1122334455667788", 17),
                fact(sources[0], "c", "scratch-205", 23),
                fact(sources[1], "d", nil, 29),
                fact(sources[2], "e", nil, 37),
                fact(sources[1], "f", "example-205", 41),
                fact(sources[0], "peer-import-v1:a", "EXAMPLE-205", 43),
                fact(sources[0], "peer-import-v1:b", "Remote-205", 47),
                fact(sources[1], "peer-import-v1:c", "Other Mac project", 53),
            ], cursor: nil)
            // #205: the other machine's "Remote-205" is no repository this Mac
            // knows, and that machine did not say it checked.
            let expected: [String: Int64] = [noProject: 164, "example-205": 84, "other mac project": 53]
            XCTAssertEqual(try projects(store), expected)
            var reassigned = expected
            reassigned[noProject] = 127
            reassigned["example-205"] = 121
            XCTAssertEqual(try projects(store, assignments: ["builder": "Example-205"]), reassigned)
            let local = try store.allFacts(installationID: "local", limit: 20)
            XCTAssertTrue(local.contains { $0.projectID == "scratch-205" })
            try UsageLiftFoldFixture.onStepClock {
                _ = try store.maintainRollups(now: AccountingCalendar.date(fromDayKey: "2026-11-20")!)
            }
            XCTAssertEqual(try projects(store), expected)
            // A later Git walk establishes this name after a closed-day
            // result was cached. Only the projection changes.
            try store.writeMetadata(key: "git_project.scratch-205", value: "Scratch-205")
            XCTAssertEqual(try projects(store), expected, "a recorded name is not a walk")
            try store.recordRepositoriesForTesting(["Scratch-205"])
            var discovered = expected
            discovered[noProject] = 141
            discovered["scratch-205"] = 23
            XCTAssertEqual(try projects(store), discovered)
            XCTAssertEqual(try store.allFacts(installationID: "local", limit: 20).map(\.contentDigest), local.map(\.contentDigest))
        }
    }
}
