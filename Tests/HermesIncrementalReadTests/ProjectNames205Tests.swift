import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #205: a name is a project only when it is a verified repository. Every
/// name here is invented.
final class ProjectNames205Tests: XCTestCase {
    private typealias Identity = UsageProjectResolver.RepositoryIdentity
    private let day = "2026-11-15"
    private let noProject = UsageProjectAssignments.noProjectPrefix
    private let claude = CLILedgerMeasurementSource.claudeCode
    private let codex = CLILedgerMeasurementSource.codexCLI
    private let hermes = HermesLedgerMeasurementSource.sessionModelUsage
    private let weekly = UsageLedgerLegacyLane.codex.measurementSource
    private var sources: [String] { [claude, codex, hermes, weekly] }

    // MARK: Fixture

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("names-205-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = IsolatedDefaults("project-names-205")
        defer { defaults.remove() }
        try UsageLedgerRollupControl.$settings.withValue(.init(defaults.defaults)) { try body(folder) }
    }

    private func open(_ folder: URL) throws -> UsageLedgerStore {
        let defaults = IsolatedDefaults("project-names-205-store")
        defer { defaults.remove() }
        let store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path,
                                         selfHostedDefaults: defaults.defaults)
        if try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey) == nil {
            _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "desk", createdAtMs: 0)
            for other in ["checked", "unchecked"] {
                try store.registerInstallation(installationID: other, machineID: other + "-machine", createdAtMs: 0)
            }
        }
        return store
    }

    private func fact(_ source: String, _ event: String, _ label: String?, _ tokens: Int64,
                      installation: String = "local") -> UsageLedgerFact {
        let time = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970) * 1_000 + 15_000
        let tool: UsageHarness = source == hermes ? .hermes : source == claude ? .claudeCode : .codexCLI
        let week = source == weekly
        return UsageLedgerFact(installationID: installation, measurementSource: source,
            sourceEventID: installation == "local" ? event : UsageLedgerMachineImport.eventIDPrefix + event,
            sourceRevision: 0, harness: tool, profileID: tool == .hermes ? "builder" : nil,
            projectID: label, childSessionID: week ? nil : event, provider: "fixture", model: "fixture",
            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: week ? .week : .day,
            dayKey: week ? nil : day, weekKey: week ? AccountingCalendar.weekKey(forMs: time) : nil,
            counts: .init(totalTokens: tokens), sourceAtMs: time, observedAtMs: time)
    }

    private func record(_ id: String, _ name: String, remote: String? = nil, own: Bool? = true, seen: Int64? = 1,
                        scratch: Bool? = false) throws -> Identity {
        var identity = Identity(commonDirectoryID: id, name: name, ownCheckout: own, seenMs: seen, scratch: scratch)
        if let remote {
            identity.origin = try XCTUnwrap(GitProjectOrigin.parse("[remote \"origin\"]\n\turl = \(remote)\n"))
        }
        return identity
    }

    /// A record as builds before #200 saved it: a name and a Git directory.
    private func old(_ id: String, _ name: String) throws -> Identity {
        try record(id, name, own: nil, seen: nil, scratch: nil)
    }

    private func save(_ records: [Identity], to store: UsageLedgerStore, reconcile: Bool = true) throws {
        try store.inTransaction {
            for (index, item) in records.enumerated() {
                // What every build so far kept: the registered name and the record.
                try store.writeMetadata(key: "git_project." + item.name.lowercased(), value: item.name)
                try store.writeMetadata(key: "git_resolution.git-path-\(item.commonDirectoryID)-\(index)",
                                        value: String(decoding: JSONEncoder().encode(item), as: UTF8.self))
            }
            if reconcile { try store.reconcileProjectAliases() }
        }
    }

    private func projects(_ store: UsageLedgerStore, from: String? = nil, to: String? = nil) throws -> [String: Int64] {
        var filter = UsageLedgerFilter(periodFrom: from ?? day, periodTo: to ?? day, measurementSources: sources)
        filter.projectAssignments = [:]
        filter.projectGroups = [:]
        let query = try store.query(filter, grouping: [.project], limit: 100)
        let groups = Dictionary(uniqueKeysWithValues: query.aggregates.map { ($0.groupKey[0] ?? "<nil>", $0.counters.totalTokens ?? 0) })
        let section = UsageReportReadModelAssembler.section(from: query, dimension: .project)
        XCTAssertEqual(section.rows.filter { $0.label == "No project" }.count, groups[noProject] == nil ? 0 : 1,
                       "one No project row, never several")
        let total = try store.query(filter, grouping: [], limit: 1).aggregates.first?.counters.totalTokens
        XCTAssertEqual(total, groups.values.reduce(0, +), "the project rows add up to the total")
        return groups
    }

    /// Repository records of other tests in this process reach every new
    /// ledger through the shared resolver. What they add to a ledger's
    /// lists, measured on a ledger that holds nothing else.
    private func ambient(_ folder: URL) throws -> (registered: Int, listed: [String]) {
        let control = folder.appendingPathComponent("control")
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        let store = try open(control)
        defer { store.close() }
        _ = try store.apply(facts: [fact(hermes, "control", nil, 1)], cursor: nil)
        let registered = Set(try store.metadataValues(withPrefix: "git_project.", limit: 10_000).map { $0.1.lowercased() })
        return (registered.count, try store.projectSettingsInventory().projects)
    }

    /// One fact for each kind of name #205 found in a real project list,
    /// with the Git records that existed for it.
    private func seedEveryKind(_ store: UsageLedgerStore, reconcile: Bool) throws {
        let lantern = "https://forge.example/owner/Lantern.git"
        try save([
            // Real projects: a checkout with an origin, one without.
            try record("lantern", "Lantern", remote: lantern),
            try record("ledgerly", "Ledgerly"),
            // A copy of Lantern under another folder name, same origin.
            try record("copy", "repo-lantern", remote: lantern, scratch: true),
            // A dated copy a tool made, with no origin: nothing proves what it copies.
            try record("dated", "lantern-2026-11-01", scratch: true),
            // A plugin a tool keeps in its own folder.
            try record("plugin", "notes-plugin", scratch: true),
            // A task folder that was a repository, recorded by an older build.
            try old("task", "t_0a1b2c3d"),
            // One generic name, two unrelated repositories.
            try old("repo-one", "repo"), try old("repo-two", "repo"),
            // The real spelling of a project another row misspells.
            try record("hub", "Tide-Pool"),
            // Records an older build saved, with nothing known about their
            // folders: one has usage, one has none.
            try old("wharf", "Wharf"), try old("unused", "Quarry"),
        ], to: store, reconcile: reconcile)
        try store.inTransaction {
            // A root a tool recorded and no walk confirmed (older builds
            // registered its name as a project).
            try store.writeMetadata(key: "git_project.recorded-root", value: "recorded-root")
        }
        _ = try store.apply(facts: [
            fact(claude, "real", "Lantern", 100),
            fact(hermes, "real-local", "Ledgerly", 50),
            fact(hermes, "older-record", "Wharf", 2),
            fact(codex, "copy", "repo-lantern", 7),
            fact(hermes, "dated-copy", "lantern-2026-11-01", 3),
            fact(hermes, "plugin", "notes-plugin", 5),
            fact(hermes, "task", "t_0a1b2c3d", 11),
            fact(hermes, "generic", "repo", 13),
            fact(hermes, "recorded-root", "recorded-root", 17),
            // Folders outside Git, kept as hints by the CLI readers.
            fact(claude, "scratch-thread", "2026-11-03-sort-the-notes-0a1b2c3d", 19),
            fact(codex, "worktree-id", "9f8e7d6c-0123456789abcdef", 23),
            fact(claude, "branch-folder", "fix-login-flow", 29),
            fact(claude, "second-spelling", "tidepool", 31),
            fact(claude, "real-spelling", "Tide-Pool", 37),
            // A weekly remainder under the account's own name.
            fact(weekly, "account", "sam", 41),
            // Another machine that does not say it checked its names.
            fact(claude, "u-scratch", "2026-11-04-tidy-the-desk-1b2c3d4e", 43, installation: "unchecked"),
            fact(claude, "u-unknown", "Orchard", 47, installation: "unchecked"),
            fact(claude, "u-known", "Lantern", 53, installation: "unchecked"),
            fact(claude, "u-private", "Other Mac project", 59, installation: "unchecked"),
            // Another machine that sends only repositories it confirmed.
            fact(claude, "c-own", "Harbor", 61, installation: "checked"),
            fact(claude, "c-known", "Lantern", 67, installation: "checked"),
        ], cursor: nil)
        try store.inTransaction {
            try store.writeMetadata(key: UsageLedgerMachineImport.namesMetadataPrefix + "checked",
                                    value: PeerUsageExchange.verifiedProjectNames)
        }
    }

    /// The tokens of `seedEveryKind`: under a real project, under no
    /// project by the rule, and the weekly remainder.
    private let localTokens: Int64 = 388
    private let everyKindTotal: Int64 = 718
    private let unlisted: Int64 = 241

    // MARK: Reports and lists

    func testEveryKindOfNonProjectNameCountsUnderNoProjectAndRealProjectsKeepTheirName() throws {
        try withFolder { folder in
            let others = try ambient(folder)
            let store = try open(folder)
            defer { store.close() }
            try seedEveryKind(store, reconcile: true)
            let week = AccountingCalendar.weekKey(forMs: Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970) * 1_000)
            let days = try projects(store)
            // Lantern: this Mac's checkout and its copy, and both other machines.
            let expected: [String: Int64] = [
                "lantern": 227, "ledgerly": 50, "wharf": 2, "tide-pool": 37, "harbor": 61, "other mac project": 59, noProject: unlisted,
            ]
            XCTAssertEqual(days, expected)
            XCTAssertEqual(days.values.reduce(0, +) + 41, everyKindTotal)
            // The weekly remainder under the account's name is no project either.
            var weeks = UsageLedgerFilter(grain: .week, periodFrom: week, periodTo: week, measurementSources: sources)
            weeks.projectAssignments = [:]; weeks.projectGroups = [:]
            let weekRows = try store.query(weeks, grouping: [.project], limit: 10).aggregates
            XCTAssertEqual(weekRows.map { $0.groupKey[0] ?? "" }, [noProject])
            XCTAssertEqual(weekRows.first?.counters.totalTokens, 41)
            // Settings offers the verified repositories, each once; the one
            // only an older build's record names, while it has usage.
            XCTAssertEqual(try store.projectSettingsInventory().projects.filter { !others.listed.contains($0) },
                           ["Lantern", "Ledgerly", "Tide-Pool", "Wharf"])
            XCTAssertNotNil(try store.verifiedProjectNames()["quarry"])
            // Nothing was rewritten: every fact keeps the name its source recorded.
            let raw = try store.allFacts(installationID: "local", limit: 100)
            XCTAssertEqual(Set(raw.compactMap(\.projectID)).count, 15)
            XCTAssertEqual(raw.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }, localTokens)
        }
    }

    func testANameComesBackWithItsUsageWhenAWalkConfirmsTheRepository() throws {
        try withFolder { folder in
            let store = try open(folder)
            defer { store.close() }
            try seedEveryKind(store, reconcile: true)
            try UsageLiftFoldFixture.onStepClock {
                _ = try store.maintainRollups(now: AccountingCalendar.date(fromDayKey: "2026-11-20")!)
            }
            XCTAssertNil(try projects(store)["orchard"])
            // This Mac finds a repository of that name; the task folder is
            // seen again and turns out to be a clone of Ledgerly.
            var task = try record("task", "t_0a1b2c3d", scratch: true)
            task.origin = GitProjectOrigin(name: "Ledgerly", repositoryID: "ledgerly")
            try save([try record("orchard", "Orchard"), task], to: store)
            let after = try projects(store)
            XCTAssertEqual(after["orchard"], 47)
            XCTAssertEqual(after["ledgerly"], 50 + 11)
            XCTAssertEqual(after.values.reduce(0, +), everyKindTotal - 41)
        }
    }

    func testOldRowsAreRegroupedOnceWithCountsAndUnchangedTotals() throws {
        try withFolder { folder in
            let others = try ambient(folder)
            // A ledger as an earlier build left it: the names registered,
            // no verified list, no record of the repair.
            var store = try open(folder)
            try seedEveryKind(store, reconcile: false)
            try store.inTransaction {
                try store.execute("DELETE FROM ledger_metadata WHERE key = '\(UsageProjectNamesRepair.progressKey)' OR key LIKE 'git_verified.%' OR key LIKE 'git_alias.%';")
                try store.execute("DELETE FROM ledger_metadata WHERE key LIKE '\(UsageLedgerMachineImport.namesMetadataPrefix)%';")
                try store.writeMetadata(key: "project_alias_version", value: "1")
            }
            store.close()
            store = try open(folder)
            defer { store.close() }
            let record = try XCTUnwrap(UsageProjectNamesRepair.record(in: store))
            XCTAssertTrue(record.done)
            XCTAssertTrue(record.totalsUnchanged)
            XCTAssertEqual(record.before.rows, 21)
            XCTAssertEqual(record.after.rows, 21)
            XCTAssertEqual(record.before.tokens, everyKindTotal)
            XCTAssertEqual(record.after.tokens, everyKindTotal)
            // Before: every registered name and every name from another
            // machine was a project (the CLI hints already were not).
            XCTAssertEqual(record.before.projects, 15)
            XCTAssertEqual(record.before.choices - others.registered, 11)
            // After: Lantern (with its copy), Ledgerly, Tide-Pool, Wharf, and
            // the label of a machine that shares no names.
            XCTAssertEqual(record.after.projects, 5)
            XCTAssertEqual(record.after.choices - others.listed.count, 4)
            let listedTokens: Int64 = 227 + 50 + 2 + 37 + 59
            XCTAssertEqual(record.after.tokensWithProject, listedTokens)
            XCTAssertEqual(record.after.tokensWithoutProject, everyKindTotal - record.after.tokensWithProject)
            // Counts only: no name or path in what the repair keeps or logs.
            let saved = try XCTUnwrap(store.metadataValue(forKey: UsageProjectNamesRepair.progressKey))
            for name in ["Lantern", "Ledgerly", "t_0a1b2c3d", "repo", "sam", "Orchard"] {
                XCTAssertFalse(saved.contains(name))
                XCTAssertFalse(UsageProjectNamesRepair.line(record).contains(name))
            }
            // The repair ran once: a second open changes nothing.
            store.close()
            let again = try open(folder)
            defer { again.close() }
            XCTAssertEqual(try again.metadataValue(forKey: UsageProjectNamesRepair.progressKey), saved)
            XCTAssertEqual(try projects(again)[noProject], unlisted + 61)
        }
    }

    // MARK: Which names are projects

    func testCopiesJoinTheirRepositoryOnlyOnARecordedFact() throws {
        let lantern = "https://forge.example/owner/Lantern.git"
        // The same origin as a repository recorded under the other name.
        var catalog = GitProjectNames.catalog(records: [
            try record("a", "Lantern", remote: lantern), try record("b", "repo-lantern", remote: lantern),
            // Lantern also has an older clone nothing is known about.
            try old("c", "Lantern"),
        ])
        XCTAssertEqual(catalog.aliases, ["repo-lantern": "Lantern"])
        XCTAssertEqual(catalog.listed, ["Lantern"])
        // A clone of a repository on this disk that has no remote of its own.
        var clone = try record("clone", "bench-review", scratch: true)
        clone.origin = GitProjectOrigin(name: "Workbench", repositoryID: "bench")
        catalog = GitProjectNames.catalog(records: [try record("bench", "Workbench"), clone])
        XCTAssertEqual(catalog.aliases, ["bench-review": "Workbench"])
        XCTAssertEqual(catalog.listed, ["Workbench"])
        // The same spelling, or a name that only looks alike, proves nothing.
        catalog = GitProjectNames.catalog(records: [try record("hub", "Tide-Pool"), try record("other", "TidePool2")])
        XCTAssertEqual(catalog.aliases, [:])
        XCTAssertEqual(Set(catalog.listed), ["Tide-Pool", "TidePool2"])
        // Two origins that go by one name are two repositories: no alias.
        catalog = GitProjectNames.catalog(records: [
            try record("x", "left", remote: "https://forge.example/one/Compass.git"),
            try record("y", "right", remote: "https://forge.example/two/Compass.git"),
        ])
        XCTAssertEqual(catalog.aliases, [:])
        // An origin's name alone verifies no folder of that name.
        catalog = GitProjectNames.catalog(records: [try record("only", "checkout-7", remote: lantern)])
        XCTAssertEqual(catalog.aliases, ["checkout-7": "Lantern"])
        XCTAssertEqual(Set(catalog.verified.keys), ["checkout-7"])
    }

    func testScratchCopiesGeneratedNamesAndSharedGenericNamesAreNoProjects() throws {
        func listed(_ records: [Identity]) -> [String] { GitProjectNames.catalog(records: records).listed }
        // A tool's own copy without an origin; what one record of a Git
        // directory knows about its place holds for its other records.
        XCTAssertEqual(listed([try record("a", "candidate", scratch: true)]), [])
        XCTAssertEqual(listed([try record("a", "candidate", scratch: true), try old("a", "candidate")]), [])
        XCTAssertEqual(listed([try record("a", "candidate", remote: "https://forge.example/o/Harbor.git", scratch: true)]), ["Harbor"])
        // Generated folder names: a hash as one part of the name.
        for name in ["t_0a1b2c3d", "9f8e7d6c-0123456789abcdef", "2026-11-03-sort-the-notes-0a1b2c3d",
                     "fix-login-flow-86675a574f2f3b39", "v1.2.0-ee8bbe9a"] {
            XCTAssertTrue(GitProjectNames.looksGenerated(name), name)
            XCTAssertEqual(listed([try old("x", name)]), [], name)
        }
        for name in ["Lantern", "tide-pool", "release-2026", "deadline", "facade", "v2", "notes.app"] {
            XCTAssertFalse(GitProjectNames.looksGenerated(name), name)
            XCTAssertEqual(listed([try old("x", name)]), [name], name)
        }
        // One name over several unrelated repositories is not one project,
        XCTAssertEqual(listed([try old("one", "repo"), try old("two", "repo"), try old("three", "repo")]), [])
        // unless one of them is anchored: its own checkout, or an origin.
        XCTAssertEqual(listed([try old("one", "Lantern"), try record("two", "Lantern")]), ["Lantern"])
        XCTAssertEqual(listed([try old("one", "Lantern"), try record("two", "Lantern", remote: "https://forge.example/o/Lantern.git", own: nil)]), ["Lantern"])
        // The home folder's own repository names nothing.
        XCTAssertEqual(listed([Identity(commonDirectoryID: "home", name: "sam", ownMarker: true)]), [])
    }

    // MARK: What a walk records

    private func makeRepository(_ folder: URL, origin: String? = nil) throws {
        let git = folder.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        if let origin {
            try "[remote \"origin\"]\n\turl = \(origin)\n".write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        }
    }

    func testAWalkRecordsWhereTheCheckoutLiesAndWhatItWasClonedFrom() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("names-205-home-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let work = home.appendingPathComponent("work/Workbench")
        let remote = home.appendingPathComponent("work/Lantern")
        let task = home.appendingPathComponent(".hermes/kanban/workspaces/t_0a1b2c3d")
        let review = home.appendingPathComponent(".hermes/cache/scratch/bench-review")
        let second = home.appendingPathComponent(".hermes/cache/scratch/audit/repo-lantern")
        let loop = home.appendingPathComponent("work/Loop")
        try makeRepository(work)
        try makeRepository(remote, origin: "git@forge.example:owner/Lantern.git")
        try makeRepository(task)
        try makeRepository(review, origin: work.path)
        try makeRepository(second, origin: "file://" + remote.appendingPathComponent(".git").path)
        try makeRepository(loop, origin: loop.path)
        let resolver = UsageProjectResolver(searchBoundary: home, homeDirectory: home, terminalHomes: [],
                                            registry: SourceRegistry(environment: [:], homeURL: home), temporaryRoots: [])
        func identity(_ folder: URL) throws -> Identity {
            try XCTUnwrap(resolver.repositoryIdentity(forWorkingDirectory: folder.appendingPathComponent("Sources").path))
        }
        let bench = try identity(work)
        XCTAssertEqual(bench.scratch, false)
        XCTAssertNil(bench.origin)
        XCTAssertEqual(try identity(task).scratch, true)
        XCTAssertNil(try identity(task).origin)
        // A clone of a repository on this disk is that repository's copy.
        let clone = try identity(review)
        XCTAssertEqual(clone.scratch, true)
        XCTAssertEqual(clone.origin, GitProjectOrigin(name: "Workbench", repositoryID: bench.commonDirectoryID))
        // A clone of a clone of the remote has the remote's origin.
        XCTAssertEqual(try identity(second).origin, try identity(remote).origin)
        XCTAssertEqual(try identity(second).origin?.name, "Lantern")
        // A repository is never its own source.
        XCTAssertNil(try identity(loop).origin)
        // No path reaches the ledger: only the name and opaque identities.
        let saved = String(decoding: try JSONEncoder().encode(clone), as: UTF8.self)
        XCTAssertFalse(saved.contains(home.path) || saved.contains("/"))
        let catalog = GitProjectNames.catalog(records: resolver.recordedRepositories.values)
        XCTAssertEqual(catalog.listed, ["Lantern", "Loop", "Workbench"])
        XCTAssertEqual(catalog.aliases, ["bench-review": "Workbench", "repo-lantern": "Lantern"])
    }

    func testARootAToolOnlyRecordedIsKeptAsAHintAndNeverRegistered() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("names-205-root-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let resolver = UsageProjectResolver(searchBoundary: home, homeDirectory: home, terminalHomes: [],
                                            registry: SourceRegistry(environment: [:], homeURL: home), temporaryRoots: [])
        XCTAssertEqual(resolver.projectID(forRecordedRepositoryRoot: home.appendingPathComponent("gone/Orchard").path), "Orchard")
        XCTAssertEqual(resolver.gitProjectNames, [])
        XCTAssertTrue(resolver.recordedRepositories.isEmpty)
    }

    func testARecordSavedEarlierLearnsWhereItsCopyLiesWithoutNewUsage() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("names-205-old-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let copy = home.appendingPathComponent(".hermes/cache/scratch/candidate")
        try makeRepository(copy)
        let registry = SourceRegistry(environment: [:], homeURL: home)
        let first = UsageProjectResolver(searchBoundary: home, homeDirectory: home, terminalHomes: [], registry: registry, temporaryRoots: [])
        let walked = try XCTUnwrap(first.repositoryIdentity(forWorkingDirectory: copy.path))
        // As an earlier build saved it: the same record without the place.
        var earlier: [String: Identity] = [:]
        for (key, value) in first.recordedRepositories {
            earlier[key] = Identity(commonDirectoryID: value.commonDirectoryID, name: value.name, ownCheckout: value.ownCheckout,
                                    linkedSinceMs: value.linkedSinceMs, seenMs: value.seenMs)
        }
        XCTAssertEqual(GitProjectNames.catalog(records: earlier.values).listed, ["candidate"])
        let resolver = UsageProjectResolver(searchBoundary: home, homeDirectory: home, terminalHomes: [], registry: registry, temporaryRoots: [])
        resolver.restoreRecordedRepositories(earlier)
        XCTAssertTrue(resolver.refreshRecordedCheckouts(now: 1_000))
        XCTAssertTrue(resolver.recordedRepositories.values.contains { $0.commonDirectoryID == walked.commonDirectoryID && $0.scratch == true })
        XCTAssertEqual(GitProjectNames.catalog(records: resolver.recordedRepositories.values).listed, [])
        XCTAssertFalse(resolver.refreshRecordedCheckouts(now: 2_000), "walked once per process")
    }

    // MARK: Another machine

    func testAPublisherSaysItsNamesAreConfirmedRepositoriesAndTheReceiverKeepsThatFact() throws {
        try withFolder { folder in
            let sender = try open(folder)
            defer { sender.close() }
            try save([try record("lantern", "Lantern")], to: sender)
            _ = try sender.apply(facts: [fact(claude, "one", "Lantern", 5), fact(claude, "two", "plain-folder", 7)], cursor: nil)
            let gate = try PeerUsageNameGate.confirmed(in: sender, refused: [])
            XCTAssertEqual(gate.project("Lantern"), "Lantern")
            XCTAssertNil(gate.project("plain-folder"))
            let defaults = IsolatedDefaults("project-names-205-wire")
            defer { defaults.remove() }
            func body(gate: PeerUsageNameGate?) throws -> Data {
                try PeerUsageExchange.encode(PeerUsageExchange.document(store: sender, machineName: nil, shareNames: true,
                                                                        defaults: defaults.defaults, nameGate: gate))
            }
            // With the gate the document says so, and the folder outside Git
            // goes out with no project at all.
            let checked = try PeerUsageExchange.decode(body(gate: gate), canonical: true)
            XCTAssertTrue(checked.verifiedProjectNames)
            XCTAssertEqual(checked.facts.compactMap(\.projectName), ["Lantern"])
            XCTAssertEqual(checked.facts.filter { $0.projectID != nil }.count, 1)
            XCTAssertEqual(try PeerUsageExchange.projectedWire(body(gate: gate)), try body(gate: gate))
            // A publisher that checks nothing (an older build) does not.
            let unchecked = try PeerUsageExchange.decode(body(gate: nil))
            XCTAssertFalse(unchecked.verifiedProjectNames)
            // Any other value is refused as canonical bytes and read as "not said".
            let altered = try PeerUsageExchange.deflateForTesting(JSONSerialization.data(withJSONObject: [
                "format": PeerUsageExchange.format, "installationID": checked.installationID, "machineID": checked.machineID,
                "machineName": "Other Mac", "ledgerSchema": 4, "facts": [], "projectNames": "everything",
            ] as [String: Any], options: [.sortedKeys]))
            XCTAssertThrowsError(try PeerUsageExchange.decode(altered, canonical: true))
            XCTAssertFalse(try PeerUsageExchange.decode(altered).verifiedProjectNames)

            try withFolder { other in
                let defaults = IsolatedDefaults("project-names-205-receiver")
                defer { defaults.remove() }
                let receiver = try UsageLedgerStore(path: other.appendingPathComponent("usage-ledger.db").path,
                                                    selfHostedDefaults: defaults.defaults)
                defer { receiver.close() }
                _ = try receiver.adoptLocalInstallation(proposedInstallationID: "receiver", machineID: "shelf", createdAtMs: 0)
                func take(_ document: PeerUsageExchange.Document) throws -> [String: Int64] {
                    let plan = try UsageLedgerMachineImport.plan(peerDocument: document, store: receiver, localMachineID: "shelf")
                    _ = try receiver.importMachinePlan(plan, importedAtMs: 1, live: true)
                    return try self.projects(receiver)
                }
                // Unchecked names are no projects; nothing is lost.
                XCTAssertEqual(try take(unchecked), [self.noProject: 12])
                XCTAssertNil(try receiver.metadataValue(forKey: UsageLedgerMachineImport.namesMetadataPrefix + unchecked.installationID))
                // The same machine on a build that checks: its repository is listed.
                XCTAssertEqual(try take(checked), ["lantern": 5, self.noProject: 7])
                XCTAssertEqual(try receiver.metadataValue(forKey: UsageLedgerMachineImport.namesMetadataPrefix + checked.installationID),
                               PeerUsageExchange.verifiedProjectNames)
                // And back: the fact is withdrawn with the document that carried it.
                XCTAssertEqual(try take(unchecked), [self.noProject: 12])
                XCTAssertNil(try receiver.metadataValue(forKey: UsageLedgerMachineImport.namesMetadataPrefix + unchecked.installationID))
            }
        }
    }
}
