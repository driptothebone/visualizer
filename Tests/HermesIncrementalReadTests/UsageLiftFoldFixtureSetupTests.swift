import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #224: `UsageLiftFoldFixture` writes its self-hosted routes with
/// `recordRouteInTransaction` (no savepoint per route) instead of
/// `UsageLedgerStore.recordSelfHostedRoute`. That is only a speed-up if the
/// ledger it leaves is the one the production function leaves: every table
/// of every schema is compared here, and the copied lines are pinned to the
/// production function's text so a change there fails this test.
final class UsageLiftFoldFixtureSetupTests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture

    private struct Route {
        let installation: String, profile: String, session: String, model: String, endpoint: String
    }

    /// Tables that name the FILE, not its contents: the companion's identity
    /// of the ledger file (device, inode, times) and per-open UUIDs. Two
    /// ledgers never share them, whatever was written.
    private static let perFileTables: Set<String> = ["companion_identity", "companion_seal", "usage_publication_state"]

    /// Every row of every table, per schema, as text (NULL kept apart from
    /// ""). Wall-clock milliseconds inside `clock` (open, check and
    /// snapshot stamps) read as "<now>"; the fixture's own times are days
    /// earlier and stay as they are.
    private static func dump(_ store: UsageLedgerStore, clock: ClosedRange<Int64>) throws -> [String: [String]] {
        func masked(_ text: String) -> String {
            if let value = Int64(text), clock.contains(value) { return "<now>" }
            return text
        }
        let schemas = try store.withStatement("PRAGMA database_list") { statement -> [String] in
            var names: [String] = []
            while try store.stepRow(statement) { if let name = store.columnText(statement, 1), name != "temp" { names.append(name) } }
            return names
        }
        var tables: [String: [String]] = [:]
        for schema in schemas {
            let names = try store.withStatement("SELECT name FROM \"\(schema)\".sqlite_master WHERE type = 'table' ORDER BY name") { statement -> [String] in
                var out: [String] = []
                while try store.stepRow(statement) { if let name = store.columnText(statement, 0) { out.append(name) } }
                return out
            }
            for name in names where !perFileTables.contains(name) {
                tables["\(schema).\(name)"] = try store.withStatement("SELECT * FROM \"\(schema)\".\"\(name)\"") { statement -> [String] in
                    var rows: [String] = []
                    while try store.stepRow(statement) {
                        rows.append((0..<sqlite3_column_count(statement)).map { column -> String in
                            if sqlite3_column_type(statement, column) == SQLITE_NULL { return "∅" }
                            return masked(store.columnText(statement, column) ?? "∅")
                        }.joined(separator: "|"))
                    }
                    return rows.sorted()
                }
            }
        }
        return tables
    }

    /// The same facts and routes on two fresh ledgers: one through the
    /// production function (a savepoint per route), one through the fixture's.
    func testTheFixtureRouteWriterLeavesTheLedgerTheProductionFunctionLeaves() throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let root = URL(fileURLWithPath: base).appendingPathComponent("vz224-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults("vz224-routes")
        defer { defaults.remove() }
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture local", prices: ["1", "2", "0.5", "0.25"]),
                                  host: Fixture.selfHostedHost, detectedModel: "default", defaults: defaults.defaults)

        var random = Fixture.Random(state: 0x224)
        let today = AccountingCalendar.dayKey(for: Fixture.now)
        var facts: [UsageLedgerFact] = []
        for offset in stride(from: 9, through: 0, by: -1) {
            let day = AccountingCalendar.dayKey(today, shiftedByDays: -offset)!
            let start = AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970
            for index in 0..<30 {
                facts.append(Fixture.randomFact(day: day, index: index, random: &random,
                                                at: Int64((start + Double(random.int(60...82_000))) * 1000)))
            }
        }
        var routes: [Route] = facts.compactMap { fact in
            guard fact.billingClass == .localSelfHosted, fact.installationID == Fixture.local, let session = fact.childSessionID else { return nil }
            return Route(installation: fact.installationID, profile: fact.profileID ?? "", session: session, model: fact.model,
                         endpoint: "http://\(Fixture.selfHostedHost):8000/v1")
        }
        XCTAssertGreaterThan(routes.count, 10, "the control needs self-hosted routes")
        // An unchanged repeat, a second host for one route (stored as ""),
        // and an endpoint and a model that are not recorded at all.
        routes += [routes[0], Route(installation: routes[1].installation, profile: routes[1].profile, session: routes[1].session,
                                    model: routes[1].model, endpoint: "http://other.local:8000/v1"),
                   Route(installation: Fixture.local, profile: "p", session: "s", model: "default", endpoint: "https://api.example.com/v1"),
                   Route(installation: Fixture.local, profile: "p", session: "s", model: "", endpoint: "http://node.local:8000/v1")]

        let started = Int64(Date().timeIntervalSince1970 * 1000) - 60_000
        func build(_ name: String, _ record: (UsageLedgerStore, Route) throws -> Void) throws -> [String: [String]] {
            let store = try UsageLedgerStore(path: root.appendingPathComponent(name).path, selfHostedDefaults: defaults.defaults)
            defer { store.close() }
            _ = try store.adoptLocalInstallation(proposedInstallationID: Fixture.local, machineID: Fixture.localMachine, createdAtMs: 1)
            try store.registerInstallation(installationID: Fixture.peer, machineID: Fixture.peerMachine, createdAtMs: 1)
            try Fixture.onStepClock {
                try UsageLedgerRollupControl.$now.withValue(Fixture.now) {
                    _ = try store.apply(facts: facts)
                    try store.inTransaction { for route in routes { try record(store, route) } }
                }
            }
            return try Self.dump(store, clock: started...(Int64(Date().timeIntervalSince1970 * 1000) + 60_000))
        }
        let production = try build("production.db") { store, route in
            try store.recordSelfHostedRoute(installation: route.installation, profile: route.profile, session: route.session,
                                            model: route.model, endpoint: route.endpoint)
        }
        let fixture = try build("fixture.db") { store, route in
            try Fixture.recordRouteInTransaction(store: store, installation: route.installation, profile: route.profile,
                                                 session: route.session, model: route.model, endpoint: route.endpoint)
        }
        XCTAssertEqual(Set(fixture.keys), Set(production.keys))
        for table in production.keys.sorted() {
            XCTAssertEqual(fixture[table], production[table], table)
        }
        // Controls: what is compared is really there, and a ledger with one
        // route fewer does not compare equal.
        XCTAssertGreaterThan(production["main.ledger_metadata"]?.filter { $0.hasPrefix("self_hosted_route.") }.count ?? 0, 10)
        XCTAssertFalse(production["main.weekly_contribution"]?.isEmpty ?? true, "the weekly projection is compared")
        XCTAssertGreaterThan(production.count, 20, "every ledger and companion table is compared")
        let skipped = routes[2]
        let fewer = try build("control.db") { store, route in
            guard route.session != skipped.session || route.profile != skipped.profile || route.model != skipped.model else { return }
            try store.recordSelfHostedRoute(installation: route.installation, profile: route.profile, session: route.session,
                                            model: route.model, endpoint: route.endpoint)
        }
        XCTAssertNotEqual(fewer, production, "one route fewer shows up in the comparison")
    }

    func testOlderGitResolutionKeyOrderDoesNotRewriteMetadata() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("visualizer-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path)
        defer { store.close() }
        let key = "git-path-metadata-order-fixture"
        let metadataKey = "git_resolution." + key
        let old = #"{"name":"Example repo","commonDirectoryID":"fixture-directory"}"#
        try store.writeMetadata(key: metadataKey, value: old)
        let identity = UsageProjectResolver.RepositoryIdentity(commonDirectoryID: "fixture-directory", name: "Example repo")
        UsageProjectResolver.shared.restoreRecordedRepositories([key: identity])
        XCTAssertNil(try store.gitResolutionUpdate(key: key, identity: identity))
        try store.reconcileProjectNames()
        XCTAssertEqual(try store.metadataValue(forKey: metadataKey), old, "key order alone does not rewrite legacy bytes")
        let updated = UsageProjectResolver.RepositoryIdentity(commonDirectoryID: "fixture-directory", name: "Renamed repo")
        UsageProjectResolver.shared.restoreRecordedRepositories([key: updated])
        try store.reconcileProjectNames()
        XCTAssertEqual(try store.metadataValue(forKey: metadataKey), #"{"commonDirectoryID":"fixture-directory","name":"Renamed repo"}"#)
    }

    /// The fixture copies these lines of the production function; a change
    /// there must be copied too (and the test above then re-proves it).
    func testTheCopiedLinesStillMatchTheProductionFunction() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ClaudeVisualizerCore/SelfHostedModels.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "public func recordSelfHostedRoute("))
        let body = String(source[start.lowerBound...].prefix(1_200))
        for line in ["guard let host = SelfHostedNameRules.host(endpoint), SelfHostedModels.safeModel(model) else { return }",
                     "let key = SelfHostedModels.routeKey(installation: installation, profile: profile, session: session, model: model)",
                     "let old = try metadataValue(forKey: key)",
                     "let value = old.map { $0 == host ? host : \"\" } ?? host",
                     "guard old != value else { return }",
                     "try inTransaction {",
                     "try explainSelfHostedWrites {",
                     "try writeMetadata(key: key, value: value)",
                     "try markSelfHostedRoute(installation: installation, profile: profile, session: session, model: model)"] {
            XCTAssertTrue(body.contains(line), "recordSelfHostedRoute changed: \(line)")
        }
    }
}
