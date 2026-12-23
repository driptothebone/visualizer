import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore

/// Synthetic protobuf and SQLite fixtures, shared by Linux and macOS CI.
final class AntigravityUsageTests: XCTestCase {
    private var root: URL!
    private let id = "aaaaaaaa-0000-4000-8000-00000000000a"
    private let other = "bbbbbbbb-0000-4000-8000-00000000000b"
    private var cli: URL { root.appendingPathComponent(".gemini/antigravity-cli/conversations") }
    private var t3: URL {
        root.appendingPathComponent(".t3/userdata/providers/antigravity/" + String(repeating: "a", count: 64)
                                    + "/antigravity-acp/conversations")
    }
    private var now: Date { AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(16 * 3600) }
    private var at: Int { Int(now.timeIntervalSince1970) - 3600 }
    private var ledger: URL { root.appendingPathComponent("data/usage-ledger.db") }

    override func setUpWithError() throws {
        // The backup reader refuses link ancestors, including macOS's /var alias.
        guard let base = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(base) }
        root = URL(fileURLWithPath: String(cString: base)).appendingPathComponent(UUID().uuidString)
        for folder in [cli, t3, ledger.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func store() throws -> UsageLedgerStore {
        let store = try UsageLedgerStore(path: ledger.path)
        try store.registerInstallation(installationID: "local", machineID: "machine", createdAtMs: 0)
        try store.writeMetadata(key: UsageLedgerStore.localInstallationKey, value: "local")
        return store
    }

    private func varint(_ n: UInt64) -> [UInt8] {
        n < 128 ? [UInt8(n)] : [UInt8(n & 127) | 128] + varint(n >> 7)
    }
    private func int(_ field: Int, _ n: Int) -> [UInt8] { varint(UInt64(field << 3)) + varint(UInt64(n)) }
    private func bytes(_ field: Int, _ data: [UInt8]) -> [UInt8] {
        varint(UInt64(field << 3 | 2)) + varint(UInt64(data.count)) + data
    }
    private func text(_ field: Int, _ value: String) -> [UInt8] { bytes(field, Array(value.utf8)) }
    private func blob(_ bytes: [UInt8]) -> String { "X'" + bytes.map { String(format: "%02x", $0) }.joined() + "'" }
    private func usage(_ key: String, input: Int = 100, output: Int = 20, model: Int = 101) -> [UInt8] {
        int(1, model) + int(2, input) + int(3, output) + text(11, key)
    }
    private func generation(_ usage: [UInt8], at seconds: Int?, model: String = "Gemini 4 Neon (High)",
                            retries: [[UInt8]] = []) -> [UInt8] {
        var data = bytes(4, usage) + text(19, model)
        if let seconds { data += bytes(9, bytes(4, int(1, seconds) + int(2, 250_000_000))) }
        for retry in retries { data += bytes(17, bytes(2, retry)) }
        return bytes(1, data)
    }
    private func row(_ index: Int, _ generation: [UInt8]) -> String {
        "INSERT INTO gen_metadata VALUES (\(index), \(blob(generation)), \(generation.count));"
    }

    private func execute(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw UsageLedgerError.invalidArgument(String(cString: sqlite3_errmsg(db)))
        }
    }

    @discardableResult
    private func fixture(_ folder: URL, _ uuid: String, _ content: String, identity: String? = nil) throws -> URL {
        let url = folder.appendingPathComponent(uuid + ".db")
        // A previous closed fixture at this path may have left persistent
        // WAL sidecars on macOS. A replacement starts with its own files.
        for suffix in ["-wal", "-shm"] where !FileManager.default.fileExists(atPath: url.path) {
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) { try FileManager.default.removeItem(at: sidecar) }
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let identity = identity ?? """
            CREATE TABLE trajectory_meta(trajectory_id TEXT, cascade_id TEXT, extra INTEGER);
            INSERT INTO trajectory_meta VALUES ('\(uuid)', '\(uuid)', 1);
            """
        try execute(db, """
            PRAGMA journal_mode=WAL;
            \(identity)
            CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB, size INTEGER);
            CREATE TABLE steps(idx INTEGER PRIMARY KEY, metadata BLOB, step_payload BLOB, extra INTEGER);
            CREATE TABLE executor_metadata(data BLOB);
            \(content)
            """)
        return url
    }

    private func link(_ rows: [(id: String, folder: URL, strength: String)]) throws -> URL {
        let url = root.appendingPathComponent(".t3/userdata/statev2.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try execute(db, """
            CREATE TABLE orchestration_v2_projection_provider_sessions(provider_session_id TEXT PRIMARY KEY,
                thread_id TEXT, driver TEXT, provider_instance_id TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_provider_threads(driver TEXT, provider_instance_id TEXT, owner_node_id TEXT,
                provider_session_id TEXT, thread_id TEXT, payload_json TEXT);
            CREATE INDEX orchestration_v2_projection_provider_threads_native_id_idx ON orchestration_v2_projection_provider_threads(
                driver,provider_instance_id,CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.nativeThreadRef.nativeId') END,thread_id)
                WHERE (CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.nativeThreadRef.nativeId') END) IS NOT NULL;
            """)
        for (i, row) in rows.enumerated() {
            let folder = row.folder.path.replacingOccurrences(of: "'", with: "''")
            try execute(db, """
                INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('s\(i)','t\(i)','antigravity','instance',
                    json_object('cwd','\(folder)'));
                INSERT INTO orchestration_v2_projection_provider_threads VALUES ('antigravity','instance',NULL,'s\(i)','t\(i)',
                    json_object('nativeThreadRef',json_object('driver','antigravity','nativeId','\(row.id)','strength','\(row.strength)')));
                """)
        }
        return url
    }

    func testT3ProjectFromTheConversationFolderAlsoRepairsRecordedUsage() throws {
        let repo = root.appendingPathComponent("Orbit")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let calls = row(0, generation(usage("a"), at: at)) + row(1, generation(usage("b"), at: at))
        let file = try fixture(t3, id, calls)
        try fixture(cli, other, row(0, generation(usage("c"), at: at)))
        let writer = try store()
        defer { writer.close() }
        let first = try AntigravityLedgerIngestion().run(home: root, store: writer, installationID: "local")
        XCTAssertEqual(first.projectsFilled, 0)
        let before = try writer.allFacts(installationID: "local", limit: 10)
        try FileManager.default.removeItem(at: file)
        let state = try link([(id, repo.appendingPathComponent("subfolder"), "strong"), (other, repo, "strong")])
        let lane = AntigravityLedgerIngestion()
        let repaired = try lane.run(home: root, store: writer, installationID: "local")
        XCTAssertEqual(repaired.factsWritten, 0)
        XCTAssertEqual(repaired.projectsFilled, 2)
        XCTAssertTrue(repaired.committed)
        let after = try writer.allFacts(installationID: "local", limit: 10)
        XCTAssertEqual(after.map(\.contentDigest).sorted(), before.map(\.contentDigest).sorted())
        XCTAssertEqual(after.compactMap(\.projectID), ["Orbit", "Orbit"])
        XCTAssertNil(after.first(where: { $0.childSessionID == other })?.projectID, "standalone CLI has no T3 binding")
        XCTAssertEqual(try lane.run(home: root, store: writer, installationID: "local").projectsFilled, 0)
        for suffix in ["-wal", "-shm", "-journal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: state.path + suffix))
        }
    }

    func testT3ProjectRejectsConflictingAndWeakLinksAndResumesByPage() throws {
        let repo = root.appendingPathComponent("Garden")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let third = UUID().uuidString.lowercased()
        for session in [id, other, third] {
            try fixture(t3, session, row(0, generation(usage("test"), at: at)))
        }
        let writer = try store()
        defer { writer.close() }
        _ = try AntigravityLedgerIngestion().run(home: root, store: writer, installationID: "local")
        _ = try link([(id, repo, "strong"), (id, root, "strong"), (other, repo, "weak"), (third, repo, "strong")])
        let projects = T3AntigravityProjects(pageSize: 1)
        func step(cancelled: Bool = false) throws -> Int {
            try projects.fill(home: root, store: writer, installation: "local", newFacts: false, isCancelled: { cancelled })
        }
        XCTAssertEqual(try step(cancelled: true), 0)
        XCTAssertEqual(try step() + step() + step(), 1)
        XCTAssertEqual(try step(), 0)
        let facts = try writer.allFacts(installationID: "local", limit: 10)
        XCTAssertEqual(facts.compactMap(\.projectID), ["Garden"])
        XCTAssertEqual(facts.first { $0.projectID != nil }?.childSessionID, third)
    }

    func testT3ProjectAppearsOnFirstCallOfNewSessionBetweenRefreshes() throws {
        let repo = root.appendingPathComponent("Signal")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let writer = try store()
        defer { writer.close() }
        let lane = AntigravityLedgerIngestion()
        try fixture(t3, id, row(0, generation(usage("a"), at: at)))
        XCTAssertEqual(try lane.run(home: root, store: writer, installationID: "local").projectsFilled, 0)
        _ = try link([(other, repo, "strong")])
        try fixture(t3, other, row(0, generation(usage("b"), at: at + 20)))
        XCTAssertEqual(try lane.run(home: root, store: writer, installationID: "local").projectsFilled, 1)
        let facts = try writer.allFacts(installationID: "local", limit: 10)
        XCTAssertNil(facts.first { $0.childSessionID == id }?.projectID)
        XCTAssertEqual(facts.first { $0.childSessionID == other }?.projectID, "Signal")
    }

    func testRealIngestionPublishesBothDaysBeforeAndAfterRollupAndBackup() throws {
        let yesterday = generation(usage("first"), at: at - 26 * 3600)
        let today = generation(usage("second") + int(4, 50) + int(5, 100) + int(9, 10), at: at)
        let undated = generation(usage("missing", input: 9000), at: nil)
        let another = generation(usage("first", input: 200), at: at - 3600)
        try fixture(t3, id, row(0, yesterday) + row(1, today) + row(2, undated))
        try fixture(cli, other, row(0, another))
        let writer = try store()
        let lane = AntigravityLedgerIngestion()
        let outcome = try UsageLedgerRollupControl.$budget.withValue(.init(days: 0, milliseconds: 0)) {
            try lane.run(home: root, store: writer, installationID: "local")
        }
        XCTAssertEqual(outcome.undatedCalls, 1)
        XCTAssertEqual(outcome.factsWritten, 3)
        XCTAssertEqual(try lane.run(home: root, store: writer, installationID: "local").filesSkippedUnchanged, 2)
        let facts = try writer.allFacts(installationID: "local", limit: 10)
        XCTAssertEqual(Set(facts.map(\.measurementSource)), Set(AntigravityRoots.measurementSources))
        XCTAssertEqual(facts.map(\.sourceAtMs).sorted(), [at - 26 * 3600, at - 3600, at].map { Int64($0) * 1000 + 250 })
        XCTAssertTrue(facts.allSatisfy { $0.billingClass == .unknown && $0.provider == "google" &&
            $0.money.map(\.kind) == [.subscriptionAPIEquivalent] && $0.pricingSnapshotID == PricingProvenance.current.snapshotID })
        XCTAssertEqual(facts.compactMap { $0.money.first?.amount.value }.sorted(), [600, 765, 900])
        XCTAssertEqual(try writer.queryText("SELECT count(*) FROM usage_hour"), "0")

        func checkPublication(_ url: URL) throws {
            let file = root.appendingPathComponent("history-\(UUID().uuidString).json")
            let publisher = UsageHistoryPublication(ledgerURL: url, fileURL: file, settings: { Data() })
            XCTAssertTrue(publisher.refresh(now: now), publisher.lastFailure ?? "no publication")
            let json = try Data(contentsOf: file)
            let analytics = try DesktopUsageAnalytics(data: json)
            let today = analytics.present(.init(range: .today, metric: .tokens, dimension: .tool), now: now)
            let yesterday = analytics.present(.init(range: .yesterday, metric: .tokens, dimension: .tool), now: now)
            XCTAssertEqual(today.stacks.count, 24)
            XCTAssertEqual(yesterday.stacks.count, 24)
            XCTAssertEqual(today.stacks.filter { $0.total > 0 }.map(\.bucket.label), ["14:00", "15:00"])
            XCTAssertEqual(today.stacks.map(\.total).filter { $0 > 0 }, [220, 270])
            XCTAssertEqual(yesterday.stacks.filter { $0.total > 0 }.map(\.bucket.label), ["13:00"])
            XCTAssertEqual(yesterday.stacks.map(\.total).filter { $0 > 0 }, [120])
            XCTAssertEqual(today.stacks.flatMap(\.segments).map(\.key), ["antigravity", "antigravity"])
            XCTAssertEqual(today.hourly?.unplaced.total, 0)
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
            let metrics = try XCTUnwrap(doc["metrics"] as? [String])
            let hours = try XCTUnwrap(doc["hours"] as? [String: Any])
            let entries = try XCTUnwrap(hours["entries"] as? [[String: Any]])
            let totals = entries.compactMap { $0["total"] as? [NSNumber] }
            let prices = try XCTUnwrap(metrics.firstIndex(of: "apiPriceMicros"))
            let spend = try XCTUnwrap(metrics.firstIndex(of: "payPerUseMicros"))
            XCTAssertEqual(totals.map { $0[prices].intValue }, [600, 900, 765])
            XCTAssertEqual(totals.map { $0[spend].intValue }, [0, 0, 0])
        }
        let cachedHour = "SELECT hour_key FROM c2.usage_day_hour WHERE harness='antigravity'"
        XCTAssertNil(try writer.queryText(cachedHour))
        try checkPublication(ledger)
        _ = try UsageLiftFoldFixture.onStepClock {
            try writer.maintainRollups(now: now)
        }
        XCTAssertEqual(try writer.queryText(cachedHour), "2026-11-13T13")
        writer.close()
        try checkPublication(ledger)

        let backup = root.appendingPathComponent("usage.visualizer-usage")
        try UsageLedgerBackup.download(from: ledger.deletingLastPathComponent(), to: backup, machineLabel: "Fixture")
        let target = root.appendingPathComponent("restored")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let restored = target.appendingPathComponent("usage-ledger.db")
        try UsageLedgerStore(path: restored.path).close()
        XCTAssertEqual(try UsageLedgerBackup.importBackup(backup, into: target), 3)
        XCTAssertEqual(try UsageLedgerBackup.importBackup(backup, into: target), 0)
        try checkPublication(restored)
    }

    func testResponseAliasesAndRetriesUseOnlySameFileModelEvidence() throws {
        let first = usage("one") + text(12, "same")
        let retries = [usage("two", model: 202), usage("three", model: 303), usage("four", model: 404)]
        let generation = generation(first, at: at, retries: retries)
        let step = bytes(8, int(1, at + 1)) + bytes(9, int(3, 80) + text(12, "same") + text(7, "alias"))
        let duplicate = bytes(9, int(2, 125) + text(7, "alias"))
        let known = self.generation(int(1, 202), at: nil, model: "gemini-4-carbon")
        let ambiguous = self.generation(int(1, 303), at: nil)
        let conflict = self.generation(int(1, 303), at: nil, model: "gemini-4-carbon")
        let sql = row(0, generation) + row(1, known) + row(2, ambiguous) + row(3, conflict)
        try fixture(t3, id, sql + "INSERT INTO steps VALUES(0,\(blob(step)),NULL,1),(1,\(blob(duplicate)),NULL,1);")
        let store = try store()
        defer { store.close() }
        let outcome = try AntigravityLedgerIngestion().run(home: root, store: store, installationID: "local")
        XCTAssertEqual(outcome.factsWritten, 4)
        let facts = try store.allFacts(installationID: "local", limit: 10)
        XCTAssertEqual(facts.map(\.model).sorted(), ["gemini-4-carbon", "gemini-4-neon-high", "unspecified", "unspecified"])
        XCTAssertEqual(facts.filter { $0.money.isEmpty }.count, 2)
        XCTAssertEqual(facts.first { $0.model == "gemini-4-neon-high" }?.counts.totalTokens, 205)
    }

    func testStrictGoogleEquivalentAndNoFallbackOrGatewayPrice() throws {
        let models = ["gemini-3.1-pro-preview", "gemini-4-neon-preview-x", "gemini-pro-orchestrator-neon",
                      "gemini-3.8-flash", "claude-opus-5-5", "nous/gemini-4-neon", "/fixture/path"]
        let rows = models.enumerated().map { i, model in
            row(i, generation(usage("id-\(i)", input: 200_000, output: 1) + int(5, 10), at: at, model: model))
        }
        try fixture(cli, id, rows.joined())
        let store = try store()
        defer { store.close() }
        let outcome = try AntigravityLedgerIngestion().run(home: root, store: store, installationID: "local")
        XCTAssertEqual(outcome.factsWritten, models.count)
        let facts = try store.allFacts(installationID: "local", limit: 10)
        XCTAssertEqual(facts.flatMap(\.money).map(\.amount.value), [800_022])
        XCTAssertTrue(facts.allSatisfy { $0.billingClass == .unknown })
        XCTAssertEqual(facts.filter { $0.model == "unspecified" }.count, 2)
    }

    func testLiveWALCommitUncommittedRollbackAndUnchangedPolls() throws {
        let file = try fixture(cli, id, row(0, generation(usage("one"), at: at)))
        let writer = try store()
        defer { writer.close() }
        let lane = AntigravityLedgerIngestion()
        func ingest() throws -> AntigravityLedgerIngestion.Outcome {
            try lane.run(home: root, store: writer, installationID: "local")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: cli.path).sorted()
        let initial = try Data(contentsOf: file)
        XCTAssertEqual(try ingest().factsWritten, 1)
        XCTAssertEqual(try Data(contentsOf: file), initial)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cli.path).sorted(), names)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try execute(db, "PRAGMA wal_autocheckpoint=0;" + row(1, generation(usage("two"), at: at)))
        let wal = URL(fileURLWithPath: file.path + "-wal")
        let committed = try Data(contentsOf: wal)
        XCTAssertFalse(committed.isEmpty)
        try execute(db, "BEGIN IMMEDIATE;" + row(2, generation(usage("three"), at: at)))
        XCTAssertEqual(try ingest().factsWritten, 1)
        XCTAssertEqual(try Data(contentsOf: wal), committed)
        XCTAssertEqual(try writer.queryText("SELECT count(*) FROM usage_fact"), "2")
        try execute(db, "ROLLBACK")
        XCTAssertEqual(try ingest().filesSkippedUnchanged, 1)

        try execute(db, "UPDATE gen_metadata SET data=\(blob(generation(usage("two", input: 450), at: at))) WHERE idx=1")
        XCTAssertEqual(try ingest().factsWritten, 1)
        XCTAssertEqual(try writer.queryText("SELECT sum(total_tokens) FROM usage_fact"), "590")
        XCTAssertEqual(try writer.queryText("SELECT max(source_revision) FROM usage_fact"), "1")
        try execute(db, "INSERT INTO gen_metadata VALUES(2,X'FF',1)")
        XCTAssertEqual(try ingest().filesUnreadable, 1)
        XCTAssertEqual(try writer.queryText("SELECT sum(total_tokens) FROM usage_fact"), "590")
        try execute(db, "DELETE FROM gen_metadata WHERE idx=2")
        XCTAssertEqual(try ingest().factsWritten, 0)
        XCTAssertEqual(try ingest().filesSkippedUnchanged, 1)
    }

    func testMalformedFileCannotPublishEvenAPartialCallOrCreateSidecars() throws {
        let valid = row(0, generation(usage("correct"), at: at))
        let wrongID = text(6, other)
        let bad = [
            row(1, [0x0b]), row(1, [0x12, 0x05, 0x41]), row(1, [0x00, 0x01]),
            row(1, [0x08]), row(1, [0x0d, 1, 2]), row(1, [0x0f, 0]),
            row(1, generation(usage("oversize"), at: at, model: String(repeating: "x", count: 1025))),
            "UPDATE trajectory_meta SET trajectory_id=trajectory_id || char(0) || 'tail', cascade_id=NULL",
            row(1, generation(int(2, Int.max) + int(3, 1), at: at)),
            row(1, generation([0x10] + varint(.max), at: at)),
            row(1, generation(text(2, "wrong wire") + int(3, 1), at: at)),
            row(1, generation(int(2, 3) + int(2, 4), at: at)),
            "UPDATE trajectory_meta SET trajectory_id='\(other)', cascade_id='\(other)'",
            "DROP TABLE trajectory_meta; CREATE TABLE trajectory_metadata_blob(data BLOB); INSERT INTO trajectory_metadata_blob VALUES(\(blob(wrongID)))",
            "ALTER TABLE gen_metadata RENAME COLUMN data TO other",
            "INSERT INTO gen_metadata VALUES(2,zeroblob(\(AntigravityConversationReader.maximumBlobBytes + 1)),1)"
        ]
        for (i, invalid) in bad.enumerated() {
            let file = try fixture(cli, UUID().uuidString, valid + invalid)
            XCTAssertEqual(AntigravityConversationReader.read(fileURL: file), .unreadable, "case \(i)")
        }
        let file = try fixture(cli, id, valid, identity: """
            CREATE TABLE trajectory_metadata_blob(data BLOB);
            INSERT INTO trajectory_metadata_blob VALUES(\(blob(text(6, id))));
            """)
        guard case .conversation(let c) = AntigravityConversationReader.read(fileURL: file) else {
            return XCTFail("matching trajectory blob")
        }
        XCTAssertEqual(c.records.count, 1)
        // A live layout missing a sidecar must never become an immutable read.
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: file.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) { try FileManager.default.removeItem(at: sidecar) }
        }
        try Data([1]).write(to: URL(fileURLWithPath: file.path + "-wal"))
        XCTAssertEqual(AntigravityConversationReader.read(fileURL: file), .unreadable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-shm"))
    }

    func testIdentitySurvivesMovesHardLinksAndCopiesWithoutReadingSettings() throws {
        let file = try fixture(cli, id, row(0, generation(usage("one"), at: at)))
        let alias = t3.appendingPathComponent(file.lastPathComponent)
        let settings = t3.deletingLastPathComponent().appendingPathComponent("settings.json")
        let store = try store()
        defer { store.close() }
        func ingest() throws -> Int {
            try AntigravityLedgerIngestion().run(home: root, store: store, installationID: "local").factsWritten
        }
        XCTAssertEqual(try ingest(), 1)
        try FileManager.default.linkItem(at: file, to: alias)
        XCTAssertEqual(AntigravityRoots.conversations(home: root)[id]?.count, 2)
        XCTAssertEqual(try ingest(), 0)
        try FileManager.default.removeItem(at: file)
        try Data(#"{"auth":{"type":"gemini-api-key"}}"#.utf8).write(to: settings)
        XCTAssertEqual(try ingest(), 0)
        try fixture(cli, id, row(0, generation(usage("one"), at: at)) + row(1, generation(usage("two"), at: at)))
        try Data(#"{"auth":{"type":"oauth-personal"}}"#.utf8).write(to: settings)
        XCTAssertEqual(try ingest(), 1)
        XCTAssertEqual(try ingest(), 0)
        XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact WHERE billing_class='unknown'"), "2")
        XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_money WHERE kind='subscriptionAPIEquivalent'"), "2")
    }

    func testHardLinkedAliasFollowsOnlyTheLiveWALAndRejectsAmbiguity() throws {
        let file = try fixture(cli, id, row(0, generation(usage("one"), at: at)))
        let alias = t3.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.linkItem(at: file, to: alias)
        let store = try store()
        defer { store.close() }
        let lane = AntigravityLedgerIngestion()
        func ingest() throws -> AntigravityLedgerIngestion.Outcome {
            try lane.run(home: root, store: store, installationID: "local")
        }
        XCTAssertEqual(try ingest().factsWritten, 1)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try execute(db, "PRAGMA wal_autocheckpoint=0;" + row(1, generation(usage("two"), at: at)))
        XCTAssertEqual(try ingest().factsWritten, 1)
        XCTAssertEqual(try ingest().filesSkippedUnchanged, 2)
        try execute(db, row(2, generation(usage("three"), at: at)))
        let sidecars = ["-wal", "-shm"].map { URL(fileURLWithPath: alias.path + $0) }
        for sidecar in sidecars { try Data([1]).write(to: sidecar) }
        XCTAssertGreaterThan(try ingest().filesUnreadable, 0)
        XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact"), "2")
        for sidecar in sidecars { try FileManager.default.removeItem(at: sidecar) }
        XCTAssertEqual(try ingest().factsWritten, 1)
        XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact WHERE measurement_source='antigravity-t3-v1'"), "3")
    }

    func testSharedSecondaryResponseKeyJoinsCopiesWithDifferentPrimaryKeys() throws {
        let first = int(2, 250) + text(12, "linked")
        try fixture(cli, id, row(0, generation(first, at: at)))
        let store = try store()
        defer { store.close() }
        let lane = AntigravityLedgerIngestion()
        XCTAssertEqual(try lane.run(home: root, store: store, installationID: "local").factsWritten, 1)
        let second = usage("main", output: 30) + text(12, "linked")
        try fixture(t3, id, row(0, generation(second, at: at)))
        XCTAssertEqual(try lane.run(home: root, store: store, installationID: "local").factsWritten, 1)
        let facts = try store.allFacts(installationID: "local", limit: 10)
        XCTAssertEqual(facts.map(\.measurementSource), [AntigravityRoots.cliMeasurementSource])
        XCTAssertEqual(facts.map(\.counts.totalTokens), [280])
    }

    func testStaleT3CopyCannotReplaceConfirmedCLICountsOrPrice() throws {
        let file = try fixture(cli, id, row(0, generation(usage("same", input: 200), at: at)))
        let store = try store()
        defer { store.close() }
        func ingest() throws -> AntigravityLedgerIngestion.Outcome {
            try AntigravityLedgerIngestion().run(home: root, store: store, installationID: "local")
        }
        XCTAssertEqual(try ingest().factsWritten, 1)
        let original = try store.allFacts(installationID: "local", limit: 10)
        try fixture(t3, id, row(0, generation(usage("same", input: 50), at: at, model: "")))
        XCTAssertEqual(try ingest().factsWritten, 0)
        XCTAssertEqual(try store.allFacts(installationID: "local", limit: 10), original)
        // A temporarily unreadable newer copy must not let an older one win.
        try Data([0]).write(to: file)
        XCTAssertEqual(try ingest().filesUnreadable, 1)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try ingest().factsWritten, 0)
        XCTAssertEqual(try store.allFacts(installationID: "local", limit: 10), original)
        try fixture(cli, id, row(0, generation(usage("same", input: 250), at: at, model: "")))
        try FileManager.default.removeItem(at: t3.appendingPathComponent(id + ".db"))
        try fixture(t3, id, row(0, generation(usage("same", input: 50, output: 35), at: at)))
        XCTAssertEqual(try ingest().factsWritten, 1)
        let merged = try XCTUnwrap(store.allFacts(installationID: "local", limit: 1).first)
        XCTAssertEqual(merged.counts.totalTokens, 285)
        XCTAssertEqual(merged.money.first?.amount.value, 1275)
        XCTAssertEqual(merged.measurementSource, AntigravityRoots.cliMeasurementSource)
    }

    func testFolderAndWireImportsCompareCallsAcrossOriginsInsteadOfDroppingWholeSessions() throws {
        try fixture(cli, id, row(0, generation(usage("same"), at: at)))
        let local = try store()
        defer { local.close() }
        _ = try AntigravityLedgerIngestion().run(home: root, store: local, installationID: "local")
        let source = try XCTUnwrap(local.allFacts(installationID: "local", limit: 1).first)
        let folder = root.appendingPathComponent("remote")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let remote = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
        try remote.registerInstallation(installationID: "remote", machineID: "other", createdAtMs: 0)
        try remote.writeMetadata(key: UsageLedgerStore.localInstallationKey, value: "remote")
        var echo = source
        echo.installationID = "remote"
        echo.measurementSource = AntigravityRoots.t3MeasurementSource
        var added = echo
        added.measurementSource = AntigravityRoots.cliMeasurementSource
        added.sourceEventID = "agy-" + String(repeating: "b", count: 64)
        _ = try remote.apply(facts: [echo, added], cursor: nil)
        let wire = try PeerUsageExchange.encode(PeerUsageExchange.document(store: remote, machineName: nil, shareNames: false))
        remote.close()
        let dropped = try UsageLedgerMachineImport.plan(folder: folder, store: local, localArchiveRoot: nil,
                                                        localMachineID: "machine", nowMs: 0)
        XCTAssertEqual(dropped.facts.map(\.measurementSource), [AntigravityRoots.cliMeasurementSource])
        XCTAssertEqual(dropped.summary.skippedFacts["call_known_to_this_mac"], 1)
        _ = PeerUsageExchange.importDocument(body: wire, store: local, localMachineID: "machine", nowMs: 1)
        XCTAssertEqual(try local.queryText("SELECT count(*) FROM usage_fact"), "2")
        XCTAssertEqual(try local.queryText("SELECT count(*) FROM usage_fact WHERE measurement_source='antigravity-t3-v1'"), "0")
    }
}
