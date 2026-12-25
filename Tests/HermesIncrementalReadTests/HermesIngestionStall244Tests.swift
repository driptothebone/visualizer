import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore

/// #244 — a Hermes profile that holds more than 4,000 sessions.
///
/// The cause, from a synthetic store: the ledger read of one profile was
/// bounded at 4,000 session rows, and one row more rejected the whole
/// profile, every round, with nothing shown. Hermes keeps about sixty days
/// of sessions, so a profile running scheduled jobs passes that bound and
/// from then on none of its usage reaches the ledger.
final class HermesIngestionStall244Tests: XCTestCase {
    /// The bound the stalled build read with.
    private static let earlierCaps = HermesLedgerSweepCaps(
        maximumSessionRows: 4_000, maximumModelRows: 8_000, maximumDecodedBytes: 8 * 1024 * 1024,
        maximumDurationMilliseconds: 2_000, busyTimeoutMilliseconds: 1_000
    )

    func testAProfilePastFourThousandSessionsStalledSilentlyAndIsNowReadInFullOnce() throws {
        let home = try directory()
        let now = Date().timeIntervalSince1970
        let database = home.appendingPathComponent(".hermes/profiles/fixture-busy/state.db")
        let fixture = try HermesFixture(database)
        // Below the earlier bound: every build reads this.
        try fixture.addSessions(0..<3_990, now: now)
        let registry = SourceRegistry(environment: [:], homeURL: home)
        let ledgerPath = home.appendingPathComponent("usage.sqlite").path
        let store = try UsageLedgerStore(path: ledgerPath)
        defer { store.close() }
        var clock = Int64(now * 1000)
        func round(_ caps: HermesLedgerSweepCaps) throws -> RegistryLedgerIngestion.Outcome {
            // An hour on: past any retry wait a failed round left behind.
            clock += 3_600_000
            return try RegistryLedgerIngestion.run(registry: registry, store: store, proposedInstallationID: "fixture",
                                                   machineID: "fixture", nowMs: clock, hermesCaps: caps)
        }

        let first = try round(Self.earlierCaps)
        XCTAssertTrue(first.readySources.contains("hermes:fixture-busy"))
        XCTAssertTrue(first.hermesStalls.isEmpty)
        XCTAssertEqual(try ledgerTokens(store), try fixture.sourceTokens(), "below the bound the ledger holds what the store holds")
        let beforeStall = try ledgerTokens(store)

        // The profile passes 4,000 sessions; earlier sessions keep working.
        try fixture.addSessions(3_990..<4_050, now: now)
        try fixture.grow(sessions: [5, 6, 7], by: 1_000, now: now)
        let missing = try fixture.sourceTokens() - beforeStall
        XCTAssertEqual(missing, 60 * 110 + 3 * 1_000)

        // THE CAUSE: with the earlier bound the whole profile is rejected.
        let sweep = HermesLedgerSourceReader.sweep(databasePath: database.path, profileID: "fixture-busy",
                                                   observedAtMs: clock, caps: Self.earlierCaps)
        XCTAssertEqual(sweep.origin, .partial)
        XCTAssertEqual(sweep.warnings, [.rowCapExceeded(table: "sessions")])
        XCTAssertTrue(sweep.sessions.isEmpty && sweep.modelRows.isEmpty, "not one row of the profile is handed on")
        let stalled = try round(Self.earlierCaps)
        XCTAssertTrue(stalled.failedSources.contains("hermes:fixture-busy"))
        XCTAssertEqual(try ledgerTokens(store), beforeStall, "none of the new usage reached the ledger")

        // It is no longer silent: the ledger records why and since when.
        XCTAssertEqual(stalled.hermesStalls.map(\.reason), [.tooManyRows])
        XCTAssertEqual(HermesLedgerStalls.current(store: store), stalled.hermesStalls)
        let since = try XCTUnwrap(stalled.hermesStalls.first?.sinceMs)
        XCTAssertEqual(since, Int64(now * 1000) + 3_600_000, "since the last round that read the profile")
        let check = try XCTUnwrap(HermesLedgerStalls.doctorCheck(registry: registry, ledgerPath: ledgerPath))
        XCTAssertEqual(check.id, "sources.hermes")
        XCTAssertEqual(check.status, "warning")
        XCTAssertTrue(check.summary.contains("1 profile (of 1) has not been read"), check.summary)
        XCTAssertTrue(check.summary.contains("more sessions than visualizer reads in one pass"), check.summary)
        XCTAssertNotNil(check.humanStep)
        XCTAssertFalse((check.summary + (check.humanStep ?? "")).contains("fixture-busy"), "counts and a reason, never a profile name")
        // …and so does every answer about usage that reaches past that time.
        let today = AccountingCalendar.dayKey(forMs: clock)
        XCTAssertTrue(try seriesReasons(store, toDay: today, harness: .hermes).contains("hermes_profile_usage_not_read"))
        XCTAssertTrue(try seriesReasons(store, toDay: today, harness: nil).contains("hermes_profile_usage_not_read"))
        XCTAssertFalse(try seriesReasons(store, toDay: today, harness: .claudeCode).contains("hermes_profile_usage_not_read"),
                       "another tool's usage is complete")
        let yesterday = try XCTUnwrap(AccountingCalendar.dayKey(AccountingCalendar.dayKey(forMs: since), shiftedByDays: -1))
        XCTAssertFalse(try seriesReasons(store, toDay: yesterday, harness: .hermes).contains("hermes_profile_usage_not_read"),
                       "a period that ends before the last successful read lacks nothing")
        let token = try XCTUnwrap(HermesLedgerStalls.warningToken(stalled.hermesStalls))
        XCTAssertTrue(token.hasPrefix("hermes_not_read:hermes:"))
        let note = try XCTUnwrap(HermesLedgerStalls.note(
            forWarningValue: String(token.dropFirst("hermes_not_read:hermes:".count)), shortDay: { $0 }
        ))
        XCTAssertTrue(note.hasPrefix("Hermes: usage of 1 profile since "), note)

        // More usage arrives while it is stalled.
        try fixture.addSessions(4_050..<4_060, now: now)

        // THE FIX: the shipped bound reads the profile. Everything the ledger
        // lacks arrives, old and new.
        let read = try round(.default)
        XCTAssertTrue(read.readySources.contains("hermes:fixture-busy"))
        XCTAssertFalse(read.failedSources.contains("hermes:fixture-busy"))
        XCTAssertEqual(try ledgerTokens(store), try fixture.sourceTokens(), "the ledger holds exactly what the store holds")
        XCTAssertEqual(try ledgerTokens(store), beforeStall + missing + 10 * 110)
        XCTAssertEqual(try ledgerTokensBySession(store), try fixture.sourceTokensBySession(), "per session, not only in total")
        XCTAssertTrue(read.hermesStalls.isEmpty, "the record is cleared by the first successful read")
        XCTAssertEqual(HermesLedgerStalls.doctorCheck(registry: registry, ledgerPath: ledgerPath)?.status, "ok")
        XCTAssertFalse(try seriesReasons(store, toDay: today, harness: .hermes).contains("hermes_profile_usage_not_read"))

        // NOTHING TWICE. The same rows read again plan nothing: each fact is
        // the growth of one source row since its stored baseline
        // (`source_cursor`, keyed by profile + session + model + route +
        // task), and a day's fact has one identity per row and day.
        let settledTotal = try ledgerTokens(store)
        _ = try round(.default)
        XCTAssertEqual(try ledgerTokens(store), settledTotal)
        // A complete read with none of the process's skip memos.
        let again = HermesLedgerSourceReader.sweep(databasePath: database.path, profileID: "fixture-busy", observedAtMs: clock + 1)
        XCTAssertEqual(again.origin, .fresh)
        XCTAssertEqual(again.sessions.count, 4_060)
        let receipt = try HermesLedgerIngestion.ingest(sweep: again, installationID: read.installationID, store: store)
        XCTAssertFalse(receipt.committed, "an unchanged store adds nothing")
        XCTAssertTrue(receipt.plan.facts.isEmpty)
        XCTAssertEqual(try ledgerTokens(store), settledTotal)
        let facts = try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: "hermes-")
        XCTAssertEqual(Set(facts.map { $0.measurementSource + "|" + $0.sourceEventID }).count, facts.count,
                       "one fact per row and day")
        // New usage after the catch-up adds its own growth and no more.
        try fixture.grow(sessions: [4_055], by: 77, now: now)
        _ = try round(.default)
        XCTAssertEqual(try ledgerTokens(store), settledTotal + 77)
    }

    /// The shipped bound is far above what a real profile holds, and the two
    /// tables' bounds are the single definition every reader uses.
    func testShippedBoundLeavesRoomForSixtyDaysOfScheduledSessions() {
        let caps = HermesLedgerSweepCaps.default
        // The busiest profile seen made about 330 sessions a day; Hermes keeps
        // about sixty days of them.
        XCTAssertGreaterThanOrEqual(caps.maximumSessionRows, 5 * 60 * 330)
        XCTAssertGreaterThanOrEqual(caps.maximumModelRows, 2 * caps.maximumSessionRows)
        XCTAssertGreaterThanOrEqual(caps.maximumModelRows, HermesLedgerHistoryCaps.default.maximumModelRows)
        // A full table of the widest rows the reader accepts still fits.
        XCTAssertGreaterThanOrEqual(caps.maximumDecodedBytes, 300 * (caps.maximumSessionRows + caps.maximumModelRows))
    }

    /// Every way a read can fail has a reason, and a reason that can clear by
    /// itself is recorded only after it has lasted.
    func testStallRecordsFollowTheRoundsAndNeverNameAProfile() throws {
        let home = try directory()
        let store = try UsageLedgerStore(path: home.appendingPathComponent("usage.sqlite").path)
        defer { store.close() }
        let tracker = HermesLedgerStallTracker()
        let start: Int64 = 1_800_000_000_000
        func reconcile(_ profiles: [String], _ observed: [String: HermesLedgerStalls.Observation], at ms: Int64,
                       complete: Bool = true) throws -> [HermesLedgerStall] {
            try HermesLedgerStalls.reconcile(store: store, profileIDs: profiles, observed: observed, scope: "fixture",
                                             nowMs: ms, profilesAreComplete: complete, tracker: tracker)
        }
        let profiles = ["fixture-a", "fixture-b", "fixture-c"]

        // A busy moment is not a stall.
        XCTAssertTrue(try reconcile(profiles, ["fixture-a": .failed(.timedOut)], at: start).isEmpty)
        XCTAssertTrue(try reconcile(profiles, ["fixture-a": .failed(.unreadable)], at: start + 9 * 60_000).isEmpty)
        // Ten minutes of it is, dated from the first failure when the profile
        // was never read.
        let lasted = try reconcile(profiles, ["fixture-a": .failed(.unreadable)], at: start + 10 * 60_000)
        XCTAssertEqual(lasted.map(\.reason), [.unreadable])
        XCTAssertEqual(lasted.first?.sinceMs, start)
        // A reason that cannot clear by itself is recorded at once.
        let two = try reconcile(profiles, ["fixture-b": .failed(.schemaChanged)], at: start + 11 * 60_000)
        XCTAssertEqual(Set(two.map(\.reason)), [.unreadable, .schemaChanged])
        // A round that did not look at a profile changes nothing; a changed
        // reason keeps the time.
        XCTAssertEqual(try reconcile(profiles, [:], at: start + 12 * 60_000), two)
        let changed = try reconcile(profiles, ["fixture-a": .failed(.tooManyRows)], at: start + 13 * 60_000)
        XCTAssertEqual(changed.first { $0.reason == .tooManyRows }?.sinceMs, start)
        // The doctor line: counts, reasons, a day and a step. No profile.
        let check = HermesLedgerStalls.doctorCheck(stalls: changed, profileCount: 3)
        XCTAssertEqual(check.status, "warning")
        XCTAssertTrue(check.summary.contains("2 profiles (of 3)"), check.summary)
        XCTAssertTrue(check.humanStep?.contains("Update visualizer") == true)
        for name in profiles { XCTAssertFalse(check.summary.contains(name)) }
        XCTAssertNotNil(HermesLedgerStalls.collectorNote(changed))
        // A read clears its record; a profile that is gone loses its record,
        // unless the caller could not list every profile this round.
        XCTAssertEqual(try reconcile(["fixture-a"], ["fixture-a": .read], at: start + 14 * 60_000, complete: false).map(\.reason),
                       [.schemaChanged])
        XCTAssertTrue(try reconcile(["fixture-a"], [:], at: start + 15 * 60_000).isEmpty)
        XCTAssertEqual(HermesLedgerStalls.doctorCheck(stalls: [], profileCount: 3).status, "ok")

        // What a failed read says about itself.
        func sweep(_ origin: HermesLedgerSweep.Origin, _ warnings: [HermesLedgerWarning]) -> HermesLedgerSweep {
            HermesLedgerSweep(profileID: "fixture-a", origin: origin, observedAtMs: start, schemaEpoch: "e",
                              modelSchemaEpoch: "m", sessions: [], modelRows: [], warnings: warnings)
        }
        XCTAssertEqual(HermesLedgerStallReason.of(sweep(.partial, [.rowCapExceeded(table: "session_model_usage")])), .tooManyRows)
        XCTAssertEqual(HermesLedgerStallReason.of(sweep(.partial, [.byteCapExceeded])), .tooLarge)
        XCTAssertEqual(HermesLedgerStallReason.of(sweep(.partial, [.unopenableSource])), .unreadable)
        XCTAssertEqual(HermesLedgerStallReason.of(sweep(.schemaDrift, [])), .schemaChanged)
        XCTAssertEqual(HermesLedgerStallReason.of(sweep(.timedOut, [.timedOut])), .timedOut)
        XCTAssertNil(HermesLedgerStallReason.of(sweep(.cancelled, [.cancelled])), "a cancelled round says nothing")
        XCTAssertNil(HermesLedgerStallReason.of(sweep(.fresh, [])))
        // Every reason reads as plain words and has a text in Analytics.
        for reason in HermesLedgerStallReason.allCases { XCTAssertFalse(reason.phrase.isEmpty) }
        XCTAssertNotNil(DesktopUsageAnalytics.reasons[HermesLedgerStalls.coverageReason])
    }

    // MARK: - Fixture

    private func directory() throws -> URL {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let root = URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent("hermes-stall-244-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func ledgerTokens(_ store: UsageLedgerStore) throws -> Int64 {
        try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: "hermes-")
            .reduce(0) { $0 + ($1.counts.totalTokens ?? 0) }
    }

    private func ledgerTokensBySession(_ store: UsageLedgerStore) throws -> [String: Int64] {
        var totals: [String: Int64] = [:]
        for fact in try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: "hermes-") {
            totals[fact.childSessionID ?? "", default: 0] += fact.counts.totalTokens ?? 0
        }
        return totals
    }

    private func seriesReasons(_ store: UsageLedgerStore, toDay: String, harness: UsageHarness?) throws -> [String] {
        let from = try XCTUnwrap(AccountingCalendar.dayKey(toDay, shiftedByDays: -6))
        return try UsageSeriesQuery.document(
            store: store, measurementSources: HermesLedgerMeasurementSource.all + ["claude-code.transcript_usage.v1"],
            grain: .day, fromDay: from, toDay: toDay, group: nil, harness: harness, billing: nil
        ).partialReasons
    }

    /// A synthetic Hermes store with the columns the ledger reads. Each
    /// session has one per-model row of 100 input and 10 output tokens.
    private final class HermesFixture {
        private var db: OpaquePointer?

        init(_ file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw NSError(domain: "fixture", code: 1) }
            try sql("""
            CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT DEFAULT 'cron', parent_session_id TEXT,
              started_at REAL, archived INTEGER DEFAULT 0, billing_provider TEXT, billing_base_url TEXT,
              billing_mode TEXT, api_call_count INTEGER DEFAULT 0, tool_call_count INTEGER DEFAULT 0,
              input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0,
              cache_write_tokens INTEGER DEFAULT 0, reasoning_tokens INTEGER DEFAULT 0, estimated_cost_usd REAL,
              actual_cost_usd REAL, cost_status TEXT, cost_source TEXT, title TEXT);
            CREATE TABLE session_model_usage (session_id TEXT, model TEXT, billing_provider TEXT DEFAULT '',
              billing_base_url TEXT DEFAULT '', billing_mode TEXT DEFAULT '', task TEXT DEFAULT '', api_call_count INTEGER DEFAULT 0,
              input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0,
              cache_write_tokens INTEGER DEFAULT 0, reasoning_tokens INTEGER DEFAULT 0, estimated_cost_usd REAL DEFAULT 0,
              actual_cost_usd REAL DEFAULT 0, cost_status TEXT, cost_source TEXT, first_seen REAL, last_seen REAL,
              PRIMARY KEY (session_id, model, billing_provider, billing_base_url, billing_mode, task));
            CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, timestamp REAL);
            """)
        }

        deinit { sqlite3_close(db) }

        private func sql(_ text: String) throws {
            var error: UnsafeMutablePointer<CChar>?
            let code = sqlite3_exec(db, text, nil, nil, &error)
            let message = error.map { String(cString: $0) } ?? "sqlite"
            sqlite3_free(error)
            guard code == SQLITE_OK else { throw NSError(domain: message, code: Int(code)) }
        }

        private static func id(_ index: Int) -> String { String(format: "fixture-session-%05d", index) }

        func addSessions(_ range: Range<Int>, now: Double) throws {
            var statements = "BEGIN;"
            for index in range {
                let id = Self.id(index)
                statements += "INSERT INTO sessions (id,started_at,input_tokens,output_tokens,api_call_count) "
                    + "VALUES ('\(id)',\(now - 900),100,10,1);"
                statements += "INSERT INTO session_model_usage (session_id,model,billing_provider,billing_mode,"
                    + "input_tokens,output_tokens,api_call_count,first_seen,last_seen) "
                    + "VALUES ('\(id)','fixture-model','fixture-provider','subscription_included',100,10,1,\(now - 900),\(now - 600));"
            }
            try sql(statements + "COMMIT;")
        }

        func grow(sessions: [Int], by tokens: Int, now: Double) throws {
            let ids = sessions.map { "'\(Self.id($0))'" }.joined(separator: ",")
            try sql("UPDATE session_model_usage SET input_tokens = input_tokens + \(tokens), last_seen = \(now - 60) "
                + "WHERE session_id IN (\(ids)); UPDATE sessions SET input_tokens = input_tokens + \(tokens) WHERE id IN (\(ids));")
        }

        func sourceTokens() throws -> Int64 { try sourceTokensBySession().values.reduce(0, +) }

        func sourceTokensBySession() throws -> [String: Int64] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT session_id, SUM(input_tokens + output_tokens + cache_read_tokens + "
                + "cache_write_tokens) FROM session_model_usage GROUP BY session_id;", -1, &statement, nil) == SQLITE_OK
            else { throw NSError(domain: "fixture", code: 2) }
            defer { sqlite3_finalize(statement) }
            var totals: [String: Int64] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                totals[String(cString: sqlite3_column_text(statement, 0))] = sqlite3_column_int64(statement, 1)
            }
            return totals
        }
    }
}
