import XCTest
import SQLite3
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class ComputerLedgerTests: XCTestCase {
    func testArchivedHermesTurnsUseRelocatedMixedCaseRegistryRoot() throws {
        let home = try directory(), moved = home.appendingPathComponent("moved")
        let now = Date().timeIntervalSince1970
        let db = moved.appendingPathComponent("profiles/MixedCase/state.db")
        try hermes(db, session: "turn-source", now: now)
        try sql(db, "ALTER TABLE messages ADD COLUMN display_kind TEXT; INSERT INTO messages VALUES (1,'turn-source','user','synthetic fixture',\(now-20),NULL);")
        let registry = SourceRegistry(environment: ["HERMES_HOME": moved.path], homeURL: home)
        let counts = HermesProviderScanService.archivedWeekTurnCounts(profileNames: ["MixedCase"], weekStart: Date(timeIntervalSince1970: now-1000), weekEnd: Date(timeIntervalSince1970: now+100), registry: registry)
        XCTAssertEqual(counts, ["MixedCase": 1])
    }

    func directory() throws -> URL {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? ".build/test-scratch", isDirectory: true).appendingPathComponent("computer-ledger-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func sql(_ file: URL, _ sql: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &error)
        let message = error.map { String(cString: $0) } ?? "SQLite"
        sqlite3_free(error)
        guard rc == SQLITE_OK else { throw NSError(domain: message, code: Int(rc)) }
    }
    func hermes(_ file: URL, session: String, now: Double) throws {
        try sql(file, """
        CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT DEFAULT 'cli', parent_session_id TEXT,
          started_at REAL, archived INTEGER DEFAULT 0, billing_provider TEXT, billing_base_url TEXT,
          billing_mode TEXT, api_call_count INTEGER DEFAULT 0, tool_call_count INTEGER DEFAULT 0,
          input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0,
          cache_write_tokens INTEGER DEFAULT 0, reasoning_tokens INTEGER DEFAULT 0, estimated_cost_usd REAL,
          actual_cost_usd REAL, cost_status TEXT, cost_source TEXT, title TEXT);
        CREATE TABLE session_model_usage (session_id TEXT, model TEXT, billing_provider TEXT DEFAULT '',
          billing_base_url TEXT DEFAULT '', billing_mode TEXT DEFAULT '', task TEXT DEFAULT '', api_call_count INTEGER DEFAULT 0,
          input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0,
          cache_write_tokens INTEGER DEFAULT 0, reasoning_tokens INTEGER DEFAULT 0, estimated_cost_usd REAL DEFAULT 0,
          actual_cost_usd REAL DEFAULT 0, cost_status TEXT, cost_source TEXT, first_seen REAL, last_seen REAL);
        CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, timestamp REAL);
        INSERT INTO sessions (id,started_at) VALUES ('\(session)',\(now-600));
        INSERT INTO session_model_usage (session_id,model,billing_provider,billing_mode,input_tokens,output_tokens,api_call_count,first_seen,last_seen)
          VALUES ('\(session)','gpt-5.2-codex','openai-codex','subscription_included',100,10,1,\(now-600),\(now-300));
        """)
    }
    func opencode(_ file: URL, session: String, now: Int64) throws {
        try sql(file, """
        CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, time_archived INTEGER);
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
        INSERT INTO session (id,time_created,time_updated) VALUES ('\(session)',\(now-600000),\(now-1000));
        INSERT INTO message VALUES ('m-\(session)','\(session)',\(now-1000),\(now-1000),'{"id":"m-\(session)","role":"assistant","providerID":"openai","modelID":"gpt-5.2-codex","cost":0,"tokens":{"input":200,"output":20,"reasoning":0,"cache":{"read":0,"write":0}}}');
        """)
    }
    func testWeeklySessionCountIsConversationsNotProfilesAndSurvivesRetention() throws {
        let now = Date()
        var ledger = HermesWeeklyLedger(weekStart: now.addingTimeInterval(-3600))
        let records = (1...10).map { index in
            HermesWeeklyLedger.RecordObservation(profileName: "one-profile", profileDisplayName: "One", sessionID: "session-\(index)", model: nil, startedAt: now.addingTimeInterval(-100), isDelegation: false, counters: .init(inputTokens: index))
        }
        ledger.fold(observations: records, activeProfiles: [], now: now)
        XCTAssertEqual(ledger.conversationCount, 10)
        ledger.fold(observations: [], activeProfiles: [], now: now.addingTimeInterval(1))
        XCTAssertEqual(ledger.conversationCount, 10)
        let restored = try JSONDecoder().decode(HermesWeeklyLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertEqual(restored.conversationCount, 10)
    }

    func testAllDiscoveredDatabasesIngestWhenOneSourceFailsAndNoRowsExist() throws {
        let home = try directory()
        let now = Date().timeIntervalSince1970
        try hermes(home.appendingPathComponent(".hermes/profiles/MixedCase/state.db"), session: "h-a", now: now)
        let broken = home.appendingPathComponent(".hermes/profiles/Broken/state.db")
        try hermes(broken, session: "h-b", now: now)
        var locked: OpaquePointer?
        XCTAssertEqual(sqlite3_open(broken.path, &locked), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(locked, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        defer { sqlite3_exec(locked, "ROLLBACK;", nil, nil, nil); sqlite3_close(locked) }
        try opencode(home.appendingPathComponent(".hermes/profiles/MixedCase/home/.local/share/opencode/opencode.db"), session: "oc-a", now: Int64(now*1000))
        let registry = SourceRegistry(environment: [:], homeURL: home)
        let store = try UsageLedgerStore(path: home.appendingPathComponent("usage.sqlite").path)
        defer { store.close() }
        let result = try RegistryLedgerIngestion.run(registry: registry, store: store, proposedInstallationID: "fixture", machineID: "fixture", nowMs: Int64(now*1000))
        XCTAssertTrue(result.readySources.contains("hermes:MixedCase"))
        XCTAssertFalse(result.readySources.contains("hermes:Broken"))
        XCTAssertTrue(result.readySources.contains("opencode:hermes:MixedCase"))
        let hermesFacts = try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: "hermes-")
        XCTAssertGreaterThan(hermesFacts.count, 0)
        XCTAssertEqual(Set(hermesFacts.compactMap(\.profileID)), ["MixedCase"])
        let ocFacts = try store.dayFacts(measurementSources: OpenCodeLedgerMeasurementSource.all, eventIDPrefix: "ocmsg-")
        XCTAssertEqual(ocFacts.count, 1)
        let again = try RegistryLedgerIngestion.run(registry: registry, store: store, proposedInstallationID: "fixture", machineID: "fixture", nowMs: Int64(now*1000)+1)
        XCTAssertTrue(again.readySources.contains("hermes:MixedCase"))
        XCTAssertEqual(try store.dayFacts(measurementSources: OpenCodeLedgerMeasurementSource.all, eventIDPrefix: "ocmsg-").count, 1)
    }
    /// 1.5.14: one round commits once. A nested step that fails rolls back
    /// only itself; the rest of the batch still lands, and a failing batch
    /// leaves nothing behind.
    func testBatchedNestedFailureRollsBackOnlyItsOwnStep() throws {
        let home = try directory()
        let store = try UsageLedgerStore(path: home.appendingPathComponent("usage.sqlite").path)
        defer { store.close() }
        struct Boom: Error {}
        try store.batched {
            _ = try store.commitRebuild(.init(metadata: [(key: "git_project.kept-a", value: "1")]))
            XCTAssertThrowsError(try store.batched {
                _ = try store.commitRebuild(.init(metadata: [(key: "git_project.dropped-b", value: "2")]))
                throw Boom()
            })
            _ = try store.commitRebuild(.init(metadata: [(key: "git_project.kept-c", value: "3")]))
        }
        XCTAssertEqual(try store.metadataValue(forKey: "git_project.kept-a"), "1")
        XCTAssertNil(try store.metadataValue(forKey: "git_project.dropped-b"), "a failed nested step leaves nothing")
        XCTAssertEqual(try store.metadataValue(forKey: "git_project.kept-c"), "3")
        XCTAssertThrowsError(try store.batched {
            _ = try store.commitRebuild(.init(metadata: [(key: "git_project.outer-d", value: "4")]))
            throw Boom()
        })
        XCTAssertNil(try store.metadataValue(forKey: "git_project.outer-d"), "a failed batch commits nothing")
        // The store is usable afterwards: no transaction left open.
        _ = try store.commitRebuild(.init(metadata: [(key: "git_project.after-e", value: "5")]))
        XCTAssertEqual(try store.metadataValue(forKey: "git_project.after-e"), "5")
    }

    /// 1.5.11: an unchanged state.db is skipped, but new usage written after
    /// that is still ingested on the next round (the skip never hides it).
    func testUnchangedHermesDatabaseIsSkippedButNewUsageStillLands() throws {
        let home = try directory()
        let now = Date().timeIntervalSince1970
        let db = home.appendingPathComponent(".hermes/profiles/Skip/state.db")
        try hermes(db, session: "s-1", now: now)
        let registry = SourceRegistry(environment: [:], homeURL: home)
        let store = try UsageLedgerStore(path: home.appendingPathComponent("usage.sqlite").path)
        defer { store.close() }
        func total() throws -> Int64 {
            try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: "hermes-")
                .reduce(0) { $0 + ($1.counts.inputTokens ?? 0) }
        }
        _ = try RegistryLedgerIngestion.run(registry: registry, store: store, proposedInstallationID: "fixture", machineID: "fixture", nowMs: Int64(now*1000))
        let first = try total()
        XCTAssertGreaterThan(first, 0)
        let idle = try RegistryLedgerIngestion.run(registry: registry, store: store, proposedInstallationID: "fixture", machineID: "fixture", nowMs: Int64(now*1000)+1)
        XCTAssertTrue(idle.readySources.contains("hermes:Skip"), "a skipped profile is still ready")
        XCTAssertEqual(try total(), first, "an unchanged database adds nothing")
        Thread.sleep(forTimeInterval: 0.05)
        try sql(db, "UPDATE session_model_usage SET input_tokens = input_tokens + 50, last_seen = \(now-200) WHERE session_id = 's-1';")
        _ = try RegistryLedgerIngestion.run(registry: registry, store: store, proposedInstallationID: "fixture", machineID: "fixture", nowMs: Int64(now*1000)+2)
        XCTAssertEqual(try total(), first + 50, "new usage after a skip is ingested")
    }
    func testArchivedCodexAndProfileHomeRootsAreDiscoveredWithoutDoubleCountingMovedFiles() throws {
        let home = try directory()
        let name = "rollout-2026-10-29T01-02-03-11111111-2222-3333-4444-555555555555.jsonl"
        let active = home.appendingPathComponent(".codex/sessions/2026/10/29")
        let archived = home.appendingPathComponent(".codex/archived_sessions")
        let profile = home.appendingPathComponent(".hermes/profiles/Beta/home/.codex/archived_sessions")
        for directory in [active, archived, profile] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        func rollout(_ id: String) -> Data {
            Data((#"{"timestamp":"2026-10-29T09:00:00Z","type":"session_meta","payload":{"id":""# + id + #"","model":"gpt-5.2-codex"}}"# + "\n" +
                #"{"timestamp":"2026-10-29T09:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":10,"total_tokens":110}}}}"# + "\n").utf8)
        }
        let bytes = rollout("11111111-2222-3333-4444-555555555555")
        try bytes.write(to: active.appendingPathComponent(name))
        try rollout("66666666-2222-3333-4444-555555555555").write(to: profile.appendingPathComponent(name.replacingOccurrences(of: "11111111", with: "66666666")))
        let registry = SourceRegistry(environment: [:], homeURL: home)
        let importer = CLILedgerImporter(configuration: .init(registry: registry, installationID: "fixture"))
        XCTAssertEqual(importer.discover().count, 2, "active/archive copies share cursor identity; profile homes are additional sources")
        let store = try UsageLedgerStore(path: home.appendingPathComponent("usage.sqlite").path)
        defer { store.close() }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        try store.registerInstallation(installationID: "fixture", machineID: "fixture", createdAtMs: nowMs)
        let result = importer.runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(result.failedFiles, 0)
        let first = try store.dayFacts(measurementSources: CLILedgerMeasurementSource.all, eventIDPrefix: "cli-day-v1-")
        XCTAssertEqual(first.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }, 220)
        let cursorIDs = try store.cursorIDs(adapterID: CLILedgerLane.codexCLI.adapterID, prefix: "cx-")
        XCTAssertEqual(cursorIDs.count, 2)
        try bytes.write(to: archived.appendingPathComponent(name))
        XCTAssertEqual(importer.discover().count, 2, "active/archive copies share a cursor")
        try FileManager.default.removeItem(at: active.appendingPathComponent(name))
        // A fresh importer must resume the durable cursor, not just its memory cache.
        let resumed = CLILedgerImporter(configuration: .init(registry: registry, installationID: "fixture"))
        XCTAssertEqual(resumed.discover().count, 2, "moving a rollout never deletes its history or duplicates its cursor")
        let moved = resumed.runRound(store: store, nowMs: nowMs + 1)
        XCTAssertEqual(moved.failedFiles, 0)
        XCTAssertEqual(try store.cursorIDs(adapterID: CLILedgerLane.codexCLI.adapterID, prefix: "cx-"), cursorIDs)
        let second = try store.dayFacts(measurementSources: CLILedgerMeasurementSource.all, eventIDPrefix: "cli-day-v1-")
        XCTAssertEqual(second.count, first.count)
        XCTAssertEqual(second.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }, 220)
    }
}
