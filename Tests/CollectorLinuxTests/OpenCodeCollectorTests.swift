import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// P4, OpenCode: a fixture `opencode.db` built here gives golden rows through
/// the P1 contract. Every test has its own temporary data folder.
final class OpenCodeCollectorTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-12T08:00:00Z")!
    private var folder: URL!
    private var dataFolder: URL { folder.appendingPathComponent("opencode", isDirectory: true) }
    private var database: URL { dataFolder.appendingPathComponent("opencode.db") }
    private var catalog: URL { folder.appendingPathComponent("models.json") }

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
        try FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private struct Row {
        var id: String
        var parent: String? = nil
        var title = "Fixture session"
        var model: String? = nil
        var cost: Double = 0
        var input = 0
        var output = 0
        var cacheRead = 0
        /// Seconds before `now`.
        var createdAgo: TimeInterval = 3_600
        var updatedAgo: TimeInterval = 60
        var archived = false
    }

    private func milliseconds(_ ago: TimeInterval) -> Int64 {
        Int64(((now.timeIntervalSince1970 - ago) * 1_000).rounded())
    }

    private func statements(_ rows: [Row], prompts: [(session: String, input: Int, cacheRead: Int)] = []) -> [String] {
        let t = FixtureDatabases.text
        var sql = [
            """
            CREATE TABLE session (
                id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT NOT NULL, title TEXT NOT NULL,
                agent TEXT, model TEXT, cost REAL, tokens_input INTEGER, tokens_output INTEGER,
                tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER,
                time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, time_archived INTEGER
            );
            """,
            """
            CREATE TABLE message (
                id TEXT PRIMARY KEY, session_id TEXT NOT NULL, time_created INTEGER NOT NULL,
                time_updated INTEGER, data TEXT NOT NULL
            );
            """,
            "CREATE INDEX message_session_time_created_id_idx ON message (session_id, time_created, id);",
        ]
        for row in rows {
            sql.append("""
            INSERT INTO session VALUES (\(t(row.id)), 'fixture-project', \(t(row.parent)), '/fixture/project',
                \(t(row.title)), 'build', \(t(row.model)), \(row.cost), \(row.input), \(row.output), 0, \(row.cacheRead), 0,
                \(milliseconds(row.createdAgo)), \(milliseconds(row.updatedAgo)),
                \(row.archived ? String(milliseconds(row.updatedAgo)) : "NULL"));
            """)
        }
        for (index, prompt) in prompts.enumerated() {
            let data = "{\"role\": \"assistant\", \"cost\": 0, \"tokens\": {\"input\": \(prompt.input), \"output\": 10, \"reasoning\": 0, \"cache\": {\"read\": \(prompt.cacheRead), \"write\": 0}}}"
            sql.append("INSERT INTO message VALUES ('msg-\(index)', \(t(prompt.session)), \(milliseconds(120)), NULL, \(t(data)));")
        }
        return sql
    }

    private static let structured = "{\"id\": \"fixture-model-gamma\", \"providerID\": \"fixture-backend-zeta\", \"variant\": null}"

    private var goldenRows: [Row] {
        [
            Row(id: "oc-root", model: Self.structured, cost: 0.51234, input: 1_000, output: 200, cacheRead: 300),
            Row(id: "oc-child", parent: "oc-root", title: "Fixture child", model: Self.structured, input: 50, output: 5,
                createdAgo: 900, updatedAgo: 90),
            Row(id: "oc-no-model", input: 10, output: 1, updatedAgo: 30),
            // Structured but missing its providerID: half an identity is none.
            Row(id: "oc-half-model", model: "{\"id\": \"fixture-model-half\"}", input: 10, output: 1, updatedAgo: 40),
            Row(id: "oc-archived", model: Self.structured, input: 10, archived: true),
            Row(id: "oc-old", model: Self.structured, input: 10, updatedAgo: 2 * 86_400),
        ]
    }

    private let opencode = CollectorProcess(pid: 31_337, executablePath: "/usr/local/lib/opencode/bin/opencode")

    private func processes(_ extra: [CollectorProcess]) -> FixedProcessTable {
        FixedProcessTable([CollectorProcess(pid: ProcessInfo.processInfo.processIdentifier,
                                            executablePath: "/usr/bin/fixture-collector")] + extra)
    }

    private func collector() -> OpenCodeCollector {
        OpenCodeCollector(databaseURL: database, modelsCatalogURL: catalog, configURLs: [])
    }

    private func writeCatalog() throws {
        let json = "{\"fixture-backend-zeta\": {\"models\": {\"fixture-model-gamma\": {\"limit\": {\"context\": 400000}}}}}"
        try Data(json.utf8).write(to: catalog)
    }

    private func json(_ row: CollectorSession) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
    }

    // MARK: - Golden rows

    func testGoldenRowsWhileOpenCodeRuns() throws {
        try FixtureDatabases.create(database, wal: true, statements(goldenRows, prompts: [("oc-root", 1_000, 200)]))
        try writeCatalog()
        let reading = try collector().collect(processes: processes([opencode]), now: now)
        XCTAssertNil(reading.rateLimits)
        // Newest activity first; archived and day-old rows are not in play.
        XCTAssertEqual(reading.sessions.map(\.id), ["oc-no-model", "oc-half-model", "oc-root"])

        let root = try XCTUnwrap(reading.sessions.first { $0.id == "oc-root" })
        XCTAssertEqual(root.provider, "opencode")
        XCTAssertEqual(root.role, "session")
        XCTAssertEqual(root.status, "available")
        XCTAssertEqual(root.operationalState, "free")
        XCTAssertEqual(root.model, "fixture-backend-zeta/fixture-model-gamma")
        XCTAssertEqual(root.backendProvider, "fixture-backend-zeta")
        XCTAssertNil(root.route)
        XCTAssertEqual(root.contextUsed, 1_200, "the latest finished call's prompt")
        XCTAssertEqual(root.contextLimit, 400_000, "OpenCode's own catalogue")
        XCTAssertEqual(root.tokens, CollectorTokens(total: 1_500))
        XCTAssertEqual(root.costs, CollectorCosts(totalUSD: 0.5123))
        XCTAssertEqual(root.timestamps?.startedAt, now.addingTimeInterval(-3_600))
        XCTAssertEqual(root.timestamps?.lastActiveAt, now.addingTimeInterval(-60))

        let child = try XCTUnwrap(root.children.first)
        XCTAssertEqual(root.children.count, 1)
        XCTAssertEqual(child.id, "oc-child")
        XCTAssertEqual(child.status, "available")
        XCTAssertEqual(child.role, OpenCodeSessionRules.subagentType)
        XCTAssertEqual(child.backendProvider, "fixture-backend-zeta")
        XCTAssertEqual(child.tokens?.total, 55)
        XCTAssertNil(child.costs, "a zero cost is not a price")

        // No decodable model: no model, no backend, no context, never the tool.
        for id in ["oc-no-model", "oc-half-model"] {
            let row = try json(try XCTUnwrap(reading.sessions.first { $0.id == id }))
            for key in ["model", "backendProvider", "route", "contextUsed", "contextLimit", "costs"] {
                XCTAssertNil(row[key], "\(id): \(key) was not read, so it is absent")
            }
            XCTAssertEqual(row["provider"] as? String, "opencode")
        }
    }

    func testGoldenRowsSurviveTheMacPath() throws {
        try FixtureDatabases.create(database, wal: true, statements(goldenRows))
        let state = CollectorState.collect(machineName: "linux-fixture", now: now, collectors: [collector()],
                                           processes: processes([opencode]))
        XCTAssertEqual(state.unreadProviders, [])
        let document = try LinuxFixtures.jsonObject(try state.encoded())
        XCTAssertEqual(document["counts"] as? [String: Int], ["total": 3, "active": 0, "available": 3, "dead": 0])
        let rows = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        let known = try XCTUnwrap(rows.first { $0["id"] as? String == "oc-root" })
        let values = [document["machineName"], known["provider"], known["model"], known["backendProvider"]]
            .compactMap { $0 as? String }
        XCTAssertEqual(Set(values).count, 4)

        let decoded = try PeerState.decode(try NetworkStateProjection.encode(try state.encoded()))
        XCTAssertEqual(decoded.sessions.count, 3)
        XCTAssertEqual(decoded.sessions.compactMap(\.model), ["fixture-backend-zeta/fixture-model-gamma"])
    }

    func testNoContextWithoutADeclaredLimit() throws {
        try FixtureDatabases.create(database, wal: true, statements(goldenRows, prompts: [("oc-root", 1_000, 200)]))
        let root = try XCTUnwrap(try collector().collect(processes: processes([opencode]), now: now)
            .sessions.first { $0.id == "oc-root" })
        XCTAssertNil(root.contextUsed)
        XCTAssertNil(root.contextLimit)
    }

    // MARK: - Reduced schema: unknown is not zero

    /// A future OpenCode that dropped or renamed the telemetry columns still
    /// reads through the core columns. Every token and cost counter is then a
    /// placeholder, not a measurement.
    func testReducedSchemaPublishesNoTokensOrCostsButKeepsTheRow() throws {
        let t = FixtureDatabases.text
        try FixtureDatabases.create(database, wal: true, [
            "CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT NOT NULL, title TEXT NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL);",
            "INSERT INTO session VALUES (\(t("oc-reduced")), '/fixture/project', 'Reduced', \(milliseconds(3_600)), \(milliseconds(60)));",
        ])
        let reading = try collector().collect(processes: processes([opencode]), now: now)
        let row = try XCTUnwrap(reading.sessions.first)
        XCTAssertEqual(reading.sessions.map(\.id), ["oc-reduced"], "the session itself is still known")
        XCTAssertEqual(row.status, "available")
        XCTAssertEqual(row.timestamps?.lastActiveAt, now.addingTimeInterval(-60))
        let document = try json(row)
        for key in ["tokens", "costs", "model", "backendProvider", "contextUsed", "contextLimit"] {
            XCTAssertNil(document[key], "\(key) was not read, so it is absent, not zero")
        }
    }

    /// The same session with a full schema and measured zero counters: a zero
    /// the database really holds is a measurement and is published.
    func testFullSchemaMeasuredZeroIsPublishedAsZero() throws {
        try FixtureDatabases.create(database, wal: true, statements([Row(id: "oc-zero", model: Self.structured)]))
        let row = try XCTUnwrap(try collector().collect(processes: processes([opencode]), now: now).sessions.first)
        XCTAssertEqual(row.tokens, CollectorTokens(total: 0))
        let tokens = try XCTUnwrap(try json(row)["tokens"] as? [String: Any])
        XCTAssertEqual((tokens["total"] as? NSNumber)?.intValue, 0)
        XCTAssertNil(row.costs, "a zero cost is still not a price")
    }

    // MARK: - Liveness

    func testNoOpenCodeProcessMeansNothingIsLive() throws {
        try FixtureDatabases.create(database, wal: true, statements(goldenRows))
        let lookalike = CollectorProcess(pid: 4_000, executablePath: "/usr/local/bin/opencode-provider")
        XCTAssertEqual(try collector().collect(processes: processes([lookalike]), now: now).sessions, [])
    }

    func testUnreadableProcessTableKeepsTheRosterAsUnknown() throws {
        try FixtureDatabases.create(database, wal: true, statements(goldenRows))
        let rows = try collector().collect(processes: FixedProcessTable([]), now: now).sessions
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.compactMap(\.status)), ["unknown"], "never a confident dead or live")
        XCTAssertEqual(Set(rows.compactMap(\.operationalState)), ["unknown"])
    }

    // MARK: - Absent versus unreadable

    func testMissingDatabaseIsAKnownEmptyReading() throws {
        XCTAssertEqual(try collector().collect(processes: processes([opencode]), now: now).sessions, [])
    }

    func testUnreadableDatabaseMakesThePassUnknown() throws {
        try Data(repeating: 0x41, count: 4_096).write(to: database)
        XCTAssertThrowsError(try collector().collect(processes: processes([opencode]), now: now)) { error in
            XCTAssertEqual(error as? OpenCodeCollector.ReadError, .databaseUnreadable)
        }
        let state = CollectorState.collect(machineName: "linux-fixture", now: now, collectors: [collector()],
                                           processes: processes([opencode]))
        XCTAssertEqual(state.unreadProviders, ["opencode"])
    }

    func testStandardPathsFollowTheMacsResolution() {
        let home = URL(fileURLWithPath: "/fixture-home")
        let plain = OpenCodeCollector.standard(environment: [:], home: home)
        XCTAssertEqual(plain.databaseURL.path, "/fixture-home/.local/share/opencode/opencode.db")
        XCTAssertEqual(plain.modelsCatalogURL?.path, "/fixture-home/.cache/opencode/models.json")
        let xdg = OpenCodeCollector.standard(environment: ["XDG_DATA_HOME": "/fixture-data"], home: home)
        XCTAssertEqual(xdg.databaseURL.path, "/fixture-data/opencode/opencode.db")
    }

    // MARK: - The source database and its WAL are untouched

    func testCleanWALDatabaseIsReadFromASnapshotAndLeftUntouched() throws {
        try FixtureDatabases.create(database, wal: true, statements(goldenRows))
        let before = FixtureDatabases.folderStamps(dataFolder)
        XCTAssertEqual(Set(before.keys), ["opencode.db"])
        XCTAssertEqual(try collector().collect(processes: processes([opencode]), now: now).sessions.count, 3)
        XCTAssertEqual(CollectorSQLite.withReadablePath(databaseURL: database) { _ in true }?.access, .privateSnapshot)
        XCTAssertEqual(FixtureDatabases.folderStamps(dataFolder), before, "no sidecar created, no byte changed")
    }

    func testLiveWALIsReadInPlaceAndNotChanged() throws {
        try FixtureDatabases.create(database, wal: true, statements(goldenRows))
        let writer = try FixtureDatabases.Writer(database)
        defer { writer.close() }
        try writer.execute(statements([Row(id: "oc-wal-only", model: Self.structured, input: 7, updatedAgo: 10)])
            .filter { $0.hasPrefix("INSERT") })
        let wal = URL(fileURLWithPath: database.path + "-wal")
        let mainBefore = try XCTUnwrap(FixtureDatabases.Stamp(database))
        let walBefore = try XCTUnwrap(FixtureDatabases.Stamp(wal))
        let namesBefore = Set(FixtureDatabases.folderStamps(dataFolder).keys)

        let rows = try collector().collect(processes: processes([opencode]), now: now).sessions
        XCTAssertEqual(rows.first?.id, "oc-wal-only", "the WAL's newest row is read")
        XCTAssertEqual(CollectorSQLite.withReadablePath(databaseURL: database) { _ in true }?.access, .inPlace)

        XCTAssertEqual(FixtureDatabases.Stamp(database), mainBefore)
        XCTAssertEqual(FixtureDatabases.Stamp(wal), walBefore)
        XCTAssertEqual(Set(FixtureDatabases.folderStamps(dataFolder).keys), namesBefore)
    }
}
