import Foundation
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

    func testUnverifiedFoldersStayRepairableButDoNotBecomeProjects() throws {
        try withLedger { store in
            XCTAssertEqual(try store.metadataValue(forKey: "git_only_project_cutoff_v1"), "0")
            try store.writeMetadata(key: "git_project.example-205", value: "Example-205")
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
            let expected: [String: Int64] = [noProject: 117, "example-205": 84, "remote-205": 47, "other mac project": 53]
            XCTAssertEqual(try projects(store), expected)
            var reassigned = expected
            reassigned[noProject] = 80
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
            var discovered = expected
            discovered[noProject] = 94
            discovered["scratch-205"] = 23
            XCTAssertEqual(try projects(store), discovered)
            XCTAssertEqual(try store.allFacts(installationID: "local", limit: 20).map(\.contentDigest), local.map(\.contentDigest))
        }
    }
}
