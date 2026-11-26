@testable import ClaudeVisualizerCore
import Foundation
import XCTest

final class LinuxSettledSignatureAuditTests: XCTestCase {
    private static let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "settled-work-150-fixture")
    private static let installationID = HermesLedgerInstallationIdentity.installationID(machineID: machineID)
    private var fixtures: [UsageFixtureHome] = []
    override func tearDown() { fixtures.forEach { $0.remove() }; fixtures = []; super.tearDown() }
    private func home() throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome(now: Date(timeIntervalSince1970: 1794654000))
        fixtures.append(fixture); return fixture
    }
    private func ledgerPath(_ fixture: UsageFixtureHome) -> String {
        fixture.dataDirectory.appendingPathComponent("usage-ledger.sqlite").path
    }
    private func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    private func round(_ fixture: UsageFixtureHome, at offset: TimeInterval) throws {
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        _ = try RegistryLedgerIngestion.run(
            registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
            store: store, proposedInstallationID: Self.installationID, machineID: Self.machineID,
            nowMs: milliseconds(fixture.now.addingTimeInterval(offset)))
    }
    private func openCodeFacts(_ fixture: UsageFixtureHome) throws -> [UsageLedgerFact] {
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        return try store.dayFacts(measurementSources: OpenCodeLedgerMeasurementSource.all, eventIDPrefix: "ocmsg-")
    }
    func testLiveOpenCodeTimeoutMustRetryUnchangedGeneration() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        _ = try round(fixture, at: 0)
        XCTAssertEqual(try openCodeFacts(fixture).count, 2)
        let ms = Int64(fixture.nowSeconds * 1000)
        let row = #"{"id":"review-third","role":"assistant","providerID":"openai","modelID":"gpt-5.2-codex","cost":0,"tokens":{"input":111,"output":12,"reasoning":0,"cache":{"read":0,"write":0}}}"#
        try UsageFixtureHome.sql(fixture.openCodeDatabase,
            "INSERT INTO message VALUES ('review-third','oc-session-1',\(ms),\(ms),'\(row)');")
        let signature = SourceSignature.of(fixture.openCodeDatabase.path)
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        var callbacks = 0
        _ = try RegistryLedgerIngestion.run(
            registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
            store: store, proposedInstallationID: Self.installationID, machineID: Self.machineID,
            nowMs: milliseconds(fixture.now) + 30_000) {
                callbacks += 1
                // #1 post-primary-history guard; #2 per-OpenCode guard;
                // #3 live sweep's first deadline check (after clock sampled).
                if callbacks == 3 {
                    Thread.sleep(forTimeInterval: Double(OpenCodeLedgerSweepCaps.default.maximumDurationMilliseconds) / 1000 + 0.080)
                }
                return false
            }
        XCTAssertGreaterThanOrEqual(callbacks, 3)
        XCTAssertEqual(SourceSignature.of(fixture.openCodeDatabase.path), signature)
        XCTAssertEqual(try openCodeFacts(fixture).count, 2, "one-time timeout prevented the new fact")
        let today = AccountingCalendar.dayKey(forMs: milliseconds(fixture.now))
        let start = AccountingCalendar.dayKey(today, shiftedByDays: -(DomainTiming.OpenCode.ledgerWindowDays - 1))!
        let direct = OpenCodeLedgerIngestion.sweep(databasePath: fixture.openCodeDatabase.path,
            fromDayKey: start, throughDayKey: today, observedAtMs: milliseconds(fixture.now))
        XCTAssertEqual(direct.origin, .fresh)
        XCTAssertEqual(direct.messages.count, 3)
        let directPlan = try OpenCodeLedgerIngestion.plan(sweep: direct, installationID: Self.installationID, store: store)
        XCTAssertEqual(directPlan.facts.count, 1, "fresh direct read can publish the new fact without a source change")
        for seconds: Int64 in [60, 331, 3600] {
            _ = try RegistryLedgerIngestion.run(
                registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
                store: store, proposedInstallationID: Self.installationID, machineID: Self.machineID,
                nowMs: milliseconds(fixture.now) + seconds * 1000)
            let facts = try openCodeFacts(fixture)
            XCTAssertEqual(facts.count, 3, "unchanged generation must recover after one-time live timeout")
        }
    }

    func testLiveOpenCodeRepeatedTimeoutsUseBoundedBackoff() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        try round(fixture, at: 0)
        try UsageFixtureHome.sql(fixture.openCodeDatabase, "UPDATE message SET time_updated = time_updated + 1;")
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        var attempts: [Int] = []
        for seconds in 30...800 {
            let before = SettledWork.shared.count(.openCodeLedgerSweeps)
            var callbacks = 0
            _ = try RegistryLedgerIngestion.run(registry: registry, store: store,
                proposedInstallationID: Self.installationID, machineID: Self.machineID,
                nowMs: milliseconds(fixture.now) + Int64(seconds) * 1000) {
                callbacks += 1
                if callbacks == 3 {
                    Thread.sleep(forTimeInterval: Double(OpenCodeLedgerSweepCaps.default.maximumDurationMilliseconds) / 1000 + 0.080)
                }
                return false
            }
            if SettledWork.shared.count(.openCodeLedgerSweeps) != before { attempts.append(seconds) }
        }
        XCTAssertEqual(attempts, [30, 60, 120, 240, 480, 780], "partial reads are not settled and retries back off 30/60/120/240/300 s")
        try round(fixture, at: 1080)
        XCTAssertEqual(try roundWork(fixture, at: 1110)[.openCodeLedgerSweeps], nil, "a complete retry settles")
    }

    private func roundWork(_ fixture: UsageFixtureHome, at seconds: Int) throws -> [SettledWork.Kind: Int] {
        let before = SettledWork.shared.snapshot()
        try round(fixture, at: Double(seconds))
        return SettledWork.shared.since(before)
    }

    func testRolledBackHermesRoundDoesNotSettleSourceOrRows() throws {
        let fixture = try home()
        try fixture.writeHermes(profile: "alpha")
        try round(fixture, at: 0)
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: "alpha"), "UPDATE session_model_usage SET input_tokens = input_tokens + 111;")
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        enum Rollback: Error { case expected }
        XCTAssertThrowsError(try store.batched {
            _ = try RegistryLedgerIngestion.run(registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
                store: store, proposedInstallationID: Self.installationID, machineID: Self.machineID,
                nowMs: milliseconds(fixture.now) + 30_000)
            throw Rollback.expected
        })
        let before = try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: HermesLedgerHistoryPlanner.liveEventPrefix)
        try round(fixture, at: 60)
        let after = try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: HermesLedgerHistoryPlanner.liveEventPrefix)
        XCTAssertGreaterThan(after.reduce(Int64(0)) { $0 + ($1.counts.inputTokens ?? 0) },
                             before.reduce(Int64(0)) { $0 + ($1.counts.inputTokens ?? 0) }, "rolled-back source and row keys must not suppress recovery")
    }

    func testRolledBackOpenCodeRoundDoesNotSettleSource() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        try round(fixture, at: 0)
        let ms = milliseconds(fixture.now)
        let row = #"{"id":"rollback-third","role":"assistant","providerID":"openai","modelID":"gpt-5.2-codex","cost":0,"tokens":{"input":111,"output":12,"reasoning":0,"cache":{"read":0,"write":0}}}"#
        try UsageFixtureHome.sql(fixture.openCodeDatabase, "INSERT INTO message VALUES ('rollback-third','oc-session-1',\(ms),\(ms),'\(row)');")
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        enum Rollback: Error { case expected }
        XCTAssertThrowsError(try store.batched {
            _ = try RegistryLedgerIngestion.run(registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
                store: store, proposedInstallationID: Self.installationID, machineID: Self.machineID,
                nowMs: ms + 30_000)
            throw Rollback.expected
        })
        XCTAssertEqual(try openCodeFacts(fixture).count, 2)
        try round(fixture, at: 60)
        XCTAssertEqual(try openCodeFacts(fixture).count, 3, "a savepoint release is not a durable settled read")
    }

    private func assertHermesStepFailureIsNotSettled(table: String, columns: [String]) throws {
        let fixture = try home()
        try fixture.writeHermes(profile: "alpha")
        try round(fixture, at: 0)
        let projection = columns.map { column in
            column == "input_tokens" ? "json_extract('invalid-json', '$') AS input_tokens" : column
        }.joined(separator: ",")
        let database = fixture.profileDatabase(profile: "alpha")
        // Real SQLITE_ERROR from sqlite3_step, not prepare, open or a mock.
        try UsageFixtureHome.sql(database, "ALTER TABLE \(table) RENAME TO failed_rows; CREATE VIEW \(table) AS SELECT \(projection) FROM failed_rows;")
        let sweep = HermesLedgerSourceReader.sweep(databasePath: database.path, profileID: "alpha",
            observedAtMs: milliseconds(fixture.now) + 30_000)
        XCTAssertFalse(sweep.isCommitEligible, "an incomplete SQL read cannot claim a fresh generation")
        XCTAssertEqual(try roundWork(fixture, at: 30)[.profileSweeps], 1)
        XCTAssertEqual(try roundWork(fixture, at: 60)[.profileSweeps], 1, "a failed step is retryable, not a source signature")
    }

    func testHermesSessionStepFailureCannotSettleSource() throws {
        try assertHermesStepFailureIsNotSettled(table: "sessions", columns: HermesLedgerSourceReader.sessionColumns)
    }

    func testHermesModelStepFailureCannotSettleSourceOrRows() throws {
        try assertHermesStepFailureIsNotSettled(table: "session_model_usage", columns: HermesLedgerSourceReader.modelColumns)
    }

    func testHermesUnreadableModelCatalogCannotSettleAbsentLane() throws {
        let fixture = try home()
        try fixture.writeHermes(profile: "alpha")
        try round(fixture, at: 0)
        let database = fixture.profileDatabase(profile: "alpha")
        try UsageFixtureHome.sql(database, "DROP TABLE session_model_usage; CREATE VIEW session_model_usage AS SELECT * FROM missing_table;")
        let sweep = HermesLedgerSourceReader.sweep(databasePath: database.path, profileID: "alpha", observedAtMs: milliseconds(fixture.now))
        XCTAssertFalse(sweep.isCommitEligible, "catalog failure is not an absent optional lane")
        XCTAssertEqual(try roundWork(fixture, at: 30)[.profileSweeps], 1)
        XCTAssertEqual(try roundWork(fixture, at: 60)[.profileSweeps], 1)
    }

    func testHistoryUnreadableActivityCatalogCannotSettleReadyMarker() throws {
        let fixture = try home()
        try fixture.writeHermes(profile: "alpha")
        let database = fixture.profileDatabase(profile: "alpha")
        try UsageFixtureHome.sql(database, "DROP TABLE messages; CREATE VIEW messages AS SELECT * FROM missing_table;")
        let source = HermesLedgerHistoryReader.read(databasePath: database.path, profileID: "alpha")
        if case .success = source { XCTFail("unreadable activity is not a complete history read") }
        try round(fixture, at: 0)
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        XCTAssertFalse(try UsageLedgerHistoryRebuild.hermesIsReady(profileID: "alpha", store: store))
    }

    func testAttributionUnreadableMessageCatalogCannotSettleStampOrMemo() throws {
        let fixture = try home()
        try fixture.writeHermes(profile: "alpha")
        try round(fixture, at: 0)
        let database = fixture.profileDatabase(profile: "alpha")
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        let namespace = ReadOnlyPseudonym.make("attribution", raw: Self.installationID + ":alpha")
        let marker = "session_attribution_stamp." + namespace
        let old = try store.metadataValue(forKey: marker)
        XCTAssertNotNil(old)
        try UsageFixtureHome.sql(database, "DROP TABLE messages; CREATE VIEW messages AS SELECT * FROM missing_table;")
        XCTAssertNil(UsageSessionAttributionReader.read(databasePath: database.path, profileID: "alpha", installationID: Self.installationID))
        try store.refreshHermesAttribution(databasePath: database.path, profileID: "alpha", installationID: Self.installationID)
        XCTAssertEqual(try store.metadataValue(forKey: marker), old, "incomplete read must not advance the stamp or learn metadata")
    }

    func testLiveOpenCodeLockRetryIsBoundedAndRecoversWithoutChangedStamps() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        try round(fixture, at: 0)
        try UsageFixtureHome.sql(fixture.openCodeDatabase, "UPDATE message SET time_updated = time_updated + 1;")
        let signature = SourceSignature.of(fixture.openCodeDatabase.path)
        let writer = try FixtureDatabases.Writer(fixture.openCodeDatabase)
        defer { writer.close() }
        try writer.execute(["BEGIN EXCLUSIVE;"])
        for seconds in [30, 31, 59, 60, 61, 119, 120] {
            let work = try roundWork(fixture, at: seconds)
            XCTAssertEqual(work[.openCodeLedgerSweeps] ?? 0, [30, 60, 120].contains(seconds) ? 1 : 0)
            XCTAssertNil(work[.ledgerWriteTransactions], "failed/deferred reads open no write transaction")
        }
        try writer.execute(["ROLLBACK;"])
        writer.close()
        XCTAssertEqual(SourceSignature.of(fixture.openCodeDatabase.path), signature)
        XCTAssertEqual(try roundWork(fixture, at: 240)[.openCodeLedgerSweeps], 1)
        XCTAssertEqual(try roundWork(fixture, at: 270), [:])
    }

    func testLiveOpenCodeConcurrentWriteCannotSettleTheNewSignature() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        try round(fixture, at: 0)
        try UsageFixtureHome.sql(fixture.openCodeDatabase, "UPDATE message SET time_updated = time_updated + 1;")
        let old = SourceSignature.of(fixture.openCodeDatabase.path)
        let store = try UsageLedgerStore(path: ledgerPath(fixture)); defer { store.close() }
        let ms = milliseconds(fixture.now)
        let row = #"{"id":"concurrent-third","role":"assistant","providerID":"openai","modelID":"gpt-5.2-codex","cost":0,"tokens":{"input":111,"output":12,"reasoning":0,"cache":{"read":0,"write":0}}}"#
        var callbacks = 0
        _ = try RegistryLedgerIngestion.run(registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
            store: store, proposedInstallationID: Self.installationID, machineID: Self.machineID,
            nowMs: ms + 30_000) {
            callbacks += 1
            // After the complete sweep, before the ingest/re-stat guard.
            if callbacks == 6 {
                do {
                    try UsageFixtureHome.sql(fixture.openCodeDatabase,
                        "INSERT INTO message VALUES ('concurrent-third','oc-session-1',\(ms),\(ms),'\(row)');")
                } catch { XCTFail("concurrent writer: \(error)") }
            }
            return false
        }
        XCTAssertGreaterThanOrEqual(callbacks, 6)
        XCTAssertNotEqual(SourceSignature.of(fixture.openCodeDatabase.path), old)
        XCTAssertEqual(try openCodeFacts(fixture).count, 2)
        try round(fixture, at: 31) // changed signature bypasses the old attempt's deadline
        XCTAssertEqual(try openCodeFacts(fixture).count, 3)
        XCTAssertEqual(try roundWork(fixture, at: 61), [:])
    }
}
