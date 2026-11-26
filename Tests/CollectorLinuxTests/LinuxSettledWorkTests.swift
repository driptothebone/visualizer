@testable import ClaudeVisualizerCore
import Foundation
import XCTest

// Named to sort AFTER LinuxCompatTests.swift (see LinuxIdleWorkRulesTests.swift).

/// #150: settled CPU. With agents working and nothing else moving, the Mac
/// spent ~16% of a core re-reading, re-planning and re-sorting inputs that had
/// not changed: the usage-ledger history rebuild on every 30-second round, the
/// Hermes ledger planner looking up every row of a working profile, session
/// attribution re-checking every record, and the Hermes scan re-resolving the
/// same conversation lineage several times per row every 3 seconds.
///
/// Every test here counts that work (`SettledWork`): N unchanged rounds do
/// none of it, and one changed input does exactly the affected work, with the
/// changed usage still counted.
final class LinuxSettledWorkTests: XCTestCase {
    private static let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "settled-work-150-fixture")
    private static let installationID = HermesLedgerInstallationIdentity.installationID(machineID: machineID)
    private static let round: TimeInterval = 30
    /// Every ledger-side kind; the lineage kinds are counted in their own tests.
    private static let ledgerKinds: [SettledWork.Kind] = [
        .historyRebuildPasses, .historyRebuildProbes, .historyLiveFactReads, .openCodeCleanupReads, .attributionReads,
        .attributionChecks, .profileSweeps, .baselineLookups, .openCodeLedgerSweeps, .ledgerWriteTransactions,
    ]

    private var fixtures: [UsageFixtureHome] = []

    override func tearDown() {
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    // MARK: Fixture

    private func home() throws -> UsageFixtureHome {
        // The fixed fixture clock (#167): with `Date()` the profile rows (an
        // hour back) and the later rounds (up to two hours on) fell on two
        // accounting days whenever the run was near New York midnight.
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        return fixture
    }

    private func ledgerPath(_ fixture: UsageFixtureHome) -> String {
        fixture.dataDirectory.appendingPathComponent("usage-ledger.sqlite").path
    }

    /// One profile database: `sessions` sessions, each with one metered
    /// per-model row, started an hour ago and last seen five minutes ago.
    private func writeProfile(_ fixture: UsageFixtureHome, _ name: String, sessions: Int, replacing: Bool = false) throws {
        let start = fixture.nowSeconds - 3_600, last = fixture.nowSeconds - 300
        var sql = (replacing ? "DROP TABLE IF EXISTS sessions;\n" : "") + UsageFixtureHome.profileSchema
        for index in 0..<sessions {
            let id = "\(name)-s\(index)"
            sql += "INSERT INTO sessions (id, started_at, input_tokens, output_tokens, api_call_count) "
                + "VALUES ('\(id)', \(start), \(1_000 + index), \(100 + index), 1);\n"
            sql += "INSERT INTO session_model_usage (session_id, model, billing_provider, billing_base_url, billing_mode, "
                + "api_call_count, input_tokens, output_tokens, first_seen, last_seen) VALUES ('\(id)', 'deepseek-chat', "
                + "'openrouter', 'https://openrouter.ai/api/v1', '', 1, \(1_000 + index), \(100 + index), \(start), \(last));\n"
        }
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: name), sql)
    }

    private func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    /// One ledger round as the Mac's ledger actor runs it (a fresh store open
    /// per round), `offset` seconds after the fixture's `now`. Returns the
    /// ledger-side work it did, counted from BEFORE the open: the store's own
    /// initialisation is part of every production round.
    @discardableResult
    private func round(_ fixture: UsageFixtureHome, at offset: TimeInterval,
                       file: StaticString = #filePath, line: UInt = #line)
        throws -> (outcome: RegistryLedgerIngestion.Outcome, work: [SettledWork.Kind: Int]) {
        let before = SettledWork.shared.snapshot()
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        let outcome = try RegistryLedgerIngestion.run(
            registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
            store: store, proposedInstallationID: Self.installationID, machineID: Self.machineID,
            nowMs: milliseconds(fixture.now.addingTimeInterval(offset)))
        let work = SettledWork.shared.since(before).filter { Self.ledgerKinds.contains($0.key) }
        return (outcome, work)
    }

    /// The live per-model facts the ledger holds for one session.
    private func liveInputTokens(_ fixture: UsageFixtureHome, session: String) throws -> Int64 {
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        return try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all,
                                  eventIDPrefix: HermesLedgerHistoryPlanner.liveEventPrefix)
            .filter { $0.childSessionID == session }
            .reduce(0) { $0 + ($1.counts.inputTokens ?? 0) }
    }

    // MARK: Ledger rounds

    /// Two profiles, no OpenCode database. On main, the missing OpenCode
    /// database kept the history rebuild unfinished, so EVERY round read all
    /// live Hermes facts and all OpenCode facts back and digested them.
    func testUnchangedRoundsReadPlanAndWriteNothing() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 30)
        try writeProfile(fixture, "beta", sessions: 30)

        let first = try round(fixture, at: 0)
        XCTAssertEqual(first.work[.historyRebuildPasses], 1, "the first round rebuilds history once")
        XCTAssertEqual(first.work[.profileSweeps], 2, "and sweeps each profile once")
        XCTAssertEqual(first.outcome.readySources.count, 2)

        for tick in 1...20 {
            let next = try round(fixture, at: Double(tick) * Self.round)
            XCTAssertEqual(next.work, [:], "unchanged round \(tick) did work: \(next.work)")
            XCTAssertEqual(next.outcome.readySources.count, 2, "both profiles stay ready")
            XCTAssertFalse(next.outcome.committed)
        }
    }

    func testOneGrowingRowIsTheOnlyRowLookedUpAndItsGrowthIsCounted() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 40)
        try writeProfile(fixture, "beta", sessions: 40)
        try round(fixture, at: 0)
        XCTAssertEqual(try round(fixture, at: Self.round).work, [:])

        // One turn in one session: 500 more input tokens, one more call.
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: "alpha"), """
        UPDATE session_model_usage SET input_tokens = input_tokens + 500, api_call_count = api_call_count + 1,
          last_seen = \(fixture.nowSeconds + 50) WHERE session_id = 'alpha-s7';
        UPDATE sessions SET input_tokens = input_tokens + 500, api_call_count = api_call_count + 1 WHERE id = 'alpha-s7';
        """)
        let changed = try round(fixture, at: 2 * Self.round)
        XCTAssertEqual(changed.work[.profileSweeps], 1, "only the changed profile is swept")
        XCTAssertEqual(changed.work[.baselineLookups], 1, "only the grown row's baseline is looked up (was 40)")
        XCTAssertEqual(changed.work[.attributionReads], 1, "the changed profile's attribution is read once")
        XCTAssertNil(changed.work[.attributionChecks], "no attribution record changed, so none is re-checked (was 40)")
        XCTAssertNil(changed.work[.historyRebuildPasses])
        XCTAssertTrue(changed.outcome.committed)
        XCTAssertEqual(try liveInputTokens(fixture, session: "alpha-s7"), 500, "the growth is counted exactly once")

        XCTAssertEqual(try round(fixture, at: 3 * Self.round).work, [:], "and the next round is idle again")

        // The same row grows again: still found, still counted.
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: "alpha"), """
        UPDATE session_model_usage SET input_tokens = input_tokens + 250, api_call_count = api_call_count + 1,
          last_seen = \(fixture.nowSeconds + 110) WHERE session_id = 'alpha-s7';
        """)
        let again = try round(fixture, at: 4 * Self.round)
        XCTAssertEqual(again.work[.baselineLookups], 1)
        XCTAssertEqual(try liveInputTokens(fixture, session: "alpha-s7"), 750)
        for other in ["alpha-s0", "alpha-s39", "beta-s7"] {
            XCTAssertEqual(try liveInputTokens(fixture, session: other), 0, "\(other) never grew")
        }
    }

    /// A database whose stamp moves without a changed row (a checkpoint, a
    /// read that touched it) is swept, but no row is planned again.
    func testATouchedButUnchangedDatabaseIsSweptButNotReplanned() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 25)
        try round(fixture, at: 0)
        try FixtureDatabases.touch(fixture.profileDatabase(profile: "alpha"), fixture.now.addingTimeInterval(45))
        let touched = try round(fixture, at: Self.round)
        XCTAssertEqual(touched.work[.profileSweeps], 1)
        XCTAssertNil(touched.work[.baselineLookups], "every row is already settled (was 25 lookups)")
        XCTAssertNil(touched.work[.attributionChecks])
        XCTAssertFalse(touched.outcome.committed)
        XCTAssertEqual(try round(fixture, at: 2 * Self.round).work, [:])
    }

    /// An unfinished rebuild (a profile whose history cannot be read) is not
    /// redone every round: unchanged inputs wait, a moved stamp waits for the
    /// retry interval, and a database that appears is picked up at once.
    func testAnUnfinishedRebuildRunsOnlyWhenItsInputsMove() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 10)
        let broken = fixture.profileDatabase(profile: "broken")
        try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: broken)

        let first = try round(fixture, at: 0)
        XCTAssertEqual(first.work[.historyRebuildPasses], 1)
        XCTAssertEqual(first.outcome.readySources.count, 1, "alpha is rebuilt, broken stays pending")
        for tick in 1...5 {
            XCTAssertEqual(try round(fixture, at: Double(tick) * Self.round).work, [:], "unchanged round \(tick)")
        }

        // The pending profile's file moves: retried, but not before the
        // retry interval has passed since the last attempt.
        try Data("still not a database".utf8).write(to: broken)
        XCTAssertNil(try round(fixture, at: 6 * Self.round).work[.historyRebuildPasses])
        let retryAt = Double(UsageLedgerHistoryRebuild.retryIntervalMilliseconds) / 1000 + 1
        XCTAssertEqual(try round(fixture, at: retryAt).work[.historyRebuildPasses], 1)
        XCTAssertEqual(try round(fixture, at: retryAt + Self.round).work, [:])

        // A database that appears is read on the very next round.
        try fixture.writeOpenCode()
        let appeared = try round(fixture, at: retryAt + 2 * Self.round)
        XCTAssertNotNil(appeared.work[.historyRebuildPasses], "the new OpenCode database is rebuilt at once")
        XCTAssertEqual(appeared.work[.openCodeLedgerSweeps], 1)
        XCTAssertTrue(appeared.outcome.committed)
        XCTAssertEqual(try round(fixture, at: retryAt + 3 * Self.round).work, [:],
                       "an unchanged OpenCode database is not swept again")
    }

    // MARK: Transient failures and newly usable sources (review pass 1)

    private func retryAfter(_ round: Int) -> TimeInterval {
        Double(UsageLedgerHistoryRebuild.retryIntervalMilliseconds) / 1000 + Double(round) * Self.round + 1
    }

    /// A real writer holding the profile database under `BEGIN EXCLUSIVE`
    /// (no write, so its file stamps never move) while a round reads it.
    private func lock(_ database: URL) throws -> FixtureDatabases.Writer {
        let writer = try FixtureDatabases.Writer(database)
        try writer.execute(["BEGIN EXCLUSIVE;"])
        return writer
    }

    private func openCodeFacts(_ fixture: UsageFixtureHome) throws -> [UsageLedgerFact] {
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        return try store.dayFacts(measurementSources: OpenCodeLedgerMeasurementSource.all, eventIDPrefix: "ocmsg-")
    }

    /// A lock that lifts with the file unchanged is retried on the next
    /// round, as on main (a failed history read used to be remembered for
    /// good, with nothing moved to retry it).
    func testALockedProfileIsRebuiltOnTheRoundAfterTheLockLifts() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 5)
        let database = fixture.profileDatabase(profile: "alpha")
        let signature = SourceSignature.of(database.path)
        let owner = try lock(database)
        let first = try round(fixture, at: 0)
        try owner.execute(["ROLLBACK;"])
        owner.close()
        XCTAssertEqual(SourceSignature.of(database.path), signature, "the lock wrote nothing: the stamps are unchanged")
        XCTAssertTrue(first.outcome.failedSources.contains("hermes:alpha"), "the locked profile failed: \(first.outcome)")
        XCTAssertEqual(first.outcome.readySources.count, 0)

        let recovered = try round(fixture, at: Self.round)
        XCTAssertEqual(recovered.work[.historyRebuildPasses], 1, "retried at base latency")
        XCTAssertEqual(recovered.outcome.readySources.count, 1, "and ready: \(recovered.outcome)")
        XCTAssertEqual(try liveInputTokens(fixture, session: "alpha-s0"), 0)
        for tick in 2...6 {
            XCTAssertEqual(try round(fixture, at: Double(tick) * Self.round).work, [:], "settled round \(tick)")
        }
    }

    /// Still locked: each retry is a schema look (no history read), the
    /// on exponential backoff capped at the retry interval; and
    /// the profile is rebuilt on the first round after the lock lifts.
    func testALongLockIsProbedCheaplyAndTheProfileRecoversWhenItLifts() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 5)
        let owner = try lock(fixture.profileDatabase(profile: "alpha"))
        let first = try round(fixture, at: 0)
        XCTAssertEqual(first.work[.historyRebuildPasses], 1)

        var probes = 0
        for tick in 1...3 {
            let held = try round(fixture, at: Double(tick) * Self.round)
            XCTAssertNil(held.work[.historyRebuildPasses], "a held lock never re-reads history (tick \(tick))")
            XCTAssertNil(held.work[.profileSweeps])
            XCTAssertEqual(held.outcome.readySources.count, 0)
            probes += held.work[.historyRebuildProbes] ?? 0
        }
        XCTAssertEqual(probes, 2, "probes at +30s and +90s, then +210s (not every round)")

        try owner.execute(["ROLLBACK;"])
        owner.close()
        XCTAssertNil(try round(fixture, at: 4 * Self.round).work[.historyRebuildPasses],
                     "inside the retry interval the next look waits")
        let recovered = try round(fixture, at: retryAfter(2))
        XCTAssertEqual(recovered.work[.historyRebuildPasses], 1)
        XCTAssertEqual(recovered.outcome.readySources.count, 1)
        XCTAssertEqual(try round(fixture, at: retryAfter(3)).work, [:])
    }

    /// The reviewer's exact shape: the first round failed under the lock,
    /// then an hour passes with the file untouched.
    func testALockThatLiftedLongAgoIsStillRetried() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 5)
        let owner = try lock(fixture.profileDatabase(profile: "alpha"))
        _ = try round(fixture, at: 0)
        try owner.execute(["ROLLBACK;"])
        owner.close()
        let later = try round(fixture, at: 3_600)
        XCTAssertEqual(later.work[.historyRebuildPasses], 1)
        XCTAssertEqual(later.outcome.readySources.count, 1)
    }

    /// Control: a stable failure is not a lock. A file that is not a
    /// database, an OpenCode database with no message and a database with a
    /// stale schema stay idle with the stamps unchanged, however long.
    func testStableEmptyAndUnreadableSourcesStayIdle() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 5)
        let broken = fixture.profileDatabase(profile: "broken")
        try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: broken)
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: "stale"), "CREATE TABLE sessions (id TEXT PRIMARY KEY);")
        try fixture.writeOpenCode()
        try UsageFixtureHome.sql(fixture.openCodeDatabase, "DELETE FROM message;")

        let first = try round(fixture, at: 0)
        XCTAssertNotNil(first.work[.historyRebuildPasses])
        XCTAssertEqual(first.outcome.readySources.count, 1, "only alpha is ready")
        for tick in 1...12 {
            XCTAssertEqual(try round(fixture, at: Double(tick) * Self.round).work, [:], "stable round \(tick)")
        }
        XCTAssertEqual(try round(fixture, at: 2 * 3_600).work, [:], "two hours on")
    }

    /// An existing OpenCode database that gets its first message is read on
    /// the next round (main did; the five-minute wait made it 301 s), and
    /// nothing else is redone.
    func testAnEmptyOpenCodeDatabaseIsIngestedOnTheRoundAfterItsFirstMessage() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 5)
        try fixture.writeOpenCode()
        try UsageFixtureHome.sql(fixture.openCodeDatabase, "DELETE FROM message;")
        let first = try round(fixture, at: 0)
        XCTAssertEqual(first.outcome.readySources.count, 1, "only alpha: OpenCode has nothing yet")
        XCTAssertEqual(try round(fixture, at: Self.round).work, [:])
        XCTAssertEqual(try openCodeFacts(fixture).count, 0)

        let ms = Int64(fixture.nowSeconds * 1000)
        let row = #"{"id":"first","role":"assistant","providerID":"openai","modelID":"gpt-5.2-codex","cost":0,"tokens":{"input":100,"output":10,"reasoning":0,"cache":{"read":0,"write":0}}}"#
        try UsageFixtureHome.sql(fixture.openCodeDatabase,
                                 "INSERT INTO message VALUES ('first','oc-session-1',\(ms),\(ms),'\(row)');")
        let arrived = try round(fixture, at: 2 * Self.round)
        XCTAssertEqual(arrived.outcome.readySources.count, 2, "OpenCode is ready on the next round: \(arrived.outcome)")
        XCTAssertEqual(try openCodeFacts(fixture).count, 1, "and its first message is counted")
        // Two rebuild calls cover the one database (the legacy primary marker
        // and the path-derived one); both are due, each is its own pass.
        XCTAssertEqual(arrived.work[.historyRebuildPasses], 2)
        XCTAssertNil(arrived.work[.historyLiveFactReads], "no Hermes history is read again")
        XCTAssertNil(arrived.work[.baselineLookups], "and no Hermes row is planned again")
        XCTAssertEqual(try round(fixture, at: 3 * Self.round).work, [:], "then idle again")
        XCTAssertEqual(try round(fixture, at: 4 * Self.round).outcome.readySources.count, 2)
    }

    /// An empty OpenCode database that keeps changing without a message
    /// (sessions, a checkpoint) only has its first message looked for.
    func testAnEmptyOpenCodeDatabaseThatMovesIsOnlyProbed() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        try UsageFixtureHome.sql(fixture.openCodeDatabase, "DELETE FROM message;")
        try round(fixture, at: 0)
        for tick in 1...4 {
            try FixtureDatabases.touch(fixture.openCodeDatabase, fixture.now.addingTimeInterval(Double(tick) * 20))
            let moved = try round(fixture, at: Double(tick) * Self.round)
            XCTAssertNil(moved.work[.historyRebuildPasses], "nothing to read yet (tick \(tick))")
            XCTAssertEqual(moved.work[.historyRebuildProbes], 2,
                           "one aggregate over the empty message table per rebuild marker (legacy primary, path)")
        }
    }

    /// A pending profile whose database is repaired (its schema completed)
    /// is rebuilt on the next round, without redoing the finished profile.
    func testARepairedHermesProfileIsRebuiltOnTheNextRoundAndOthersAreNotRedone() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 6)
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: "beta"), "CREATE TABLE sessions (id TEXT PRIMARY KEY);")
        let first = try round(fixture, at: 0)
        XCTAssertEqual(first.outcome.readySources.count, 1, "alpha only: \(first.outcome)")
        XCTAssertTrue(try historyReady(fixture, "alpha"))
        XCTAssertFalse(try historyReady(fixture, "beta"))
        let alphaBefore = try hermesFacts(fixture, profile: "alpha")
        XCTAssertFalse(alphaBefore.isEmpty)
        XCTAssertEqual(try round(fixture, at: Self.round).work, [:], "a stale schema alone waits for a change")

        try writeProfile(fixture, "beta", sessions: 4, replacing: true)
        let repaired = try round(fixture, at: 2 * Self.round)
        XCTAssertEqual(repaired.outcome.readySources.count, 2, "beta is rebuilt on the next round: \(repaired.outcome)")
        XCTAssertEqual(repaired.work[.historyRebuildPasses], 1)
        XCTAssertTrue(try historyReady(fixture, "beta"))
        XCTAssertEqual(try hermesFacts(fixture, profile: "alpha"), alphaBefore, "alpha's finished history is untouched")
        XCTAssertFalse(try hermesFacts(fixture, profile: "beta").isEmpty)
        XCTAssertEqual(try round(fixture, at: 3 * Self.round).work, [:])
    }

    private func historyReady(_ fixture: UsageFixtureHome, _ profile: String) throws -> Bool {
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        return try UsageLedgerHistoryRebuild.hermesIsReady(profileID: profile, store: store)
    }

    private func hermesFacts(_ fixture: UsageFixtureHome, profile: String) throws -> [UsageLedgerFact] {
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        return try [HermesLedgerHistoryPlanner.liveEventPrefix, HermesLedgerHistoryPlanner.historyEventPrefix]
            .flatMap { try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: $0) }
            .filter { $0.profileID == profile }
            .sorted { ($0.sourceEventID, $0.sourceAtMs) < ($1.sourceEventID, $1.sourceAtMs) }
    }

    // MARK: Pass-2 transient failures (#150)

    private func rebuild(_ fixture: UsageFixtureHome, store: UsageLedgerStore, at seconds: Int64,
                         profiles: [UsageLedgerHistoryRebuild.HermesProfileDatabase] = [],
                         openCode: Bool = false, cancelled: () -> Bool = { false }) throws -> UsageLedgerHistoryRebuild.Outcome {
        try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: profiles,
            openCodeDatabasePath: openCode ? fixture.openCodeDatabase.path : nil,
            proposedInstallationID: Self.installationID, machineID: Self.machineID,
            nowMs: milliseconds(fixture.now) + seconds * 1000,
            hermesCaps: HermesLedgerHistoryCaps(maximumDurationMilliseconds: 30, busyTimeoutMilliseconds: 1),
            openCodeCaps: OpenCodeLedgerSweepCaps(busyTimeoutMilliseconds: 1), isCancelled: cancelled)
    }

    func testPass2TransientTimeoutRecoversWithUnchangedStamps() throws {
        let fixture = try home()
        try writeProfile(fixture, "alpha", sessions: 1)
        let path = fixture.profileDatabase(profile: "alpha").path
        let signature = SourceSignature.of(path)
        let profiles = [UsageLedgerHistoryRebuild.HermesProfileDatabase(profileID: "alpha", databasePath: path)]
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        var callbacks = 0
        let first = try rebuild(fixture, store: store, at: 0, profiles: profiles) {
            callbacks += 1
            // run checks twice before read samples its deadline; the third
            // callback is inside the first row, exactly the reviewer's stall.
            if callbacks == 3 { Thread.sleep(forTimeInterval: 0.080) }
            return false
        }
        XCTAssertEqual(first.hermesProfilesFailed, ["alpha"])
        XCTAssertFalse(try UsageLedgerHistoryRebuild.hermesIsReady(profileID: "alpha", store: store))
        if case .failure(let failure) = HermesLedgerHistoryReader.read(
            databasePath: path, profileID: "alpha",
            caps: HermesLedgerHistoryCaps(maximumDurationMilliseconds: 30, busyTimeoutMilliseconds: 1)) {
            XCTFail("same caps/stamps are immediately readable: \(failure)")
        }
        XCTAssertEqual(SourceSignature.of(path), signature)
        let recovered = try rebuild(fixture, store: store, at: 30, profiles: profiles)
        XCTAssertEqual(recovered.hermesProfilesRebuilt, ["alpha"])
        XCTAssertTrue(try UsageLedgerHistoryRebuild.hermesIsReady(profileID: "alpha", store: store))
        XCTAssertFalse(try hermesFacts(fixture, profile: "alpha").isEmpty)
        let before = SettledWork.shared.snapshot()
        _ = try rebuild(fixture, store: store, at: 60, profiles: profiles)
        XCTAssertEqual(SettledWork.shared.since(before), [:], "recovered history settles completely")
    }

    func testPass2WindowLockRecoversAfterAllSixExpensiveRetries() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        let signature = SourceSignature.of(fixture.openCodeDatabase.path)
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        // No write: earliest-message lookup succeeds, then a real exclusive
        // lock makes the window read fail on initial + all six retries.
        for attempt in 0...6 {
            var owner: FixtureDatabases.Writer?
            var lockError: Error?
            let outcome = try rebuild(fixture, store: store, at: Int64(attempt * 301), openCode: true) {
                if owner == nil && lockError == nil {
                    do { owner = try self.lock(fixture.openCodeDatabase) } catch { lockError = error }
                }
                return false
            }
            try owner?.execute(["ROLLBACK;"])
            owner?.close()
            if let lockError { throw lockError }
            XCTAssertEqual(outcome.openCodeWindowsFailed, 1, "expensive attempt \(attempt)")
            XCTAssertEqual(SourceSignature.of(fixture.openCodeDatabase.path), signature)
        }
        XCTAssertFalse(try UsageLedgerHistoryRebuild.openCodeIsReady(store: store))
        XCTAssertEqual(try openCodeFacts(fixture).count, 0)
        let before = SettledWork.shared.snapshot()
        let recovered = try rebuild(fixture, store: store, at: 2107, openCode: true)
        XCTAssertEqual(SettledWork.shared.since(before)[.historyRebuildProbes], 1,
                       "after the expensive budget, readiness must precede the next sweep")
        XCTAssertEqual(recovered.openCodeWindows, 1, "no lifetime negative cache after retry six")
        XCTAssertTrue(try UsageLedgerHistoryRebuild.openCodeIsReady(store: store))
        XCTAssertEqual(try openCodeFacts(fixture).count, 2)
        XCTAssertEqual(SourceSignature.of(fixture.openCodeDatabase.path), signature)
    }

    func testPass2PermanentLockUsesBoundedBackoffAndKeepsProbing() throws {
        let fixture = try home()
        try fixture.writeOpenCode()
        let store = try UsageLedgerStore(path: ledgerPath(fixture))
        defer { store.close() }
        var owner: FixtureDatabases.Writer?
        var lockError: Error?
        let first = try rebuild(fixture, store: store, at: 0, openCode: true) {
            if owner == nil && lockError == nil {
                do { owner = try self.lock(fixture.openCodeDatabase) } catch { lockError = error }
            }
            return false
        }
        defer { try? owner?.execute(["ROLLBACK;"]); owner?.close() }
        if let lockError { throw lockError }
        XCTAssertEqual(first.openCodeWindowsFailed, 1)
        var active: [Int] = []
        for second in 1...2100 {
            let before = SettledWork.shared.snapshot()
            _ = try rebuild(fixture, store: store, at: Int64(second), openCode: true)
            let work = SettledWork.shared.since(before)
            if !work.isEmpty { active.append(second) }
            XCTAssertNil(work[.ledgerWriteTransactions], "held lock must never write (\(second))")
            if second > 1050 {
                XCTAssertNil(work[.historyRebuildPasses], "budget spent: only cheap read probes")
                XCTAssertNil(work[.openCodeLedgerSweeps])
            }
        }
        XCTAssertEqual(active, [30, 90, 210, 450, 750, 1050, 1350, 1650, 1950],
                       "exponential 30s backoff, capped at 300s, forever (not every round)")
    }
    // MARK: The store's own initialisation (review pass 1)

    private func openAndClose(_ fixture: UsageFixtureHome) throws {
        try UsageLedgerStore(path: ledgerPath(fixture)).close()
    }

    /// Opening a settled ledger writes nothing: no write transaction for the
    /// hourly tables or the pricing snapshot, counted from before the open.
    func testOpeningASettledLedgerTakesNoWriteTransaction() throws {
        let fixture = try home()
        let first = SettledWork.shared.snapshot()
        try openAndClose(fixture)
        XCTAssertGreaterThan(SettledWork.shared.since(first)[.ledgerWriteTransactions] ?? 0, 0, "the first open creates the ledger")
        for open in 1...5 {
            let before = SettledWork.shared.snapshot()
            try openAndClose(fixture)
            XCTAssertEqual(SettledWork.shared.since(before)[.ledgerWriteTransactions] ?? 0, 0, "open \(open) wrote")
        }
    }

    /// Controls: a missing hourly table and a different pricing registry
    /// are still written, once, and then the ledger is settled again.
    func testSchemaAndPricingChangesStillWriteOnOpen() throws {
        let fixture = try home()
        try openAndClose(fixture)

        // #206: every edit below comes from another connection, which the
        // ledger cannot tell from an older build or another tool. Since
        // e955d98 (#177 C2, "fingerprint only when another writer may have
        // changed the ledger") such an open resets the disposable companion
        // and writes its rollup state and its content revision again: two
        // write transactions of its own. Measure that first, on an edit that
        // leaves the schema alone, so the hourly tables keep their own count.
        try UsageFixtureHome.sql(URL(fileURLWithPath: ledgerPath(fixture)),
                                 "INSERT INTO ledger_metadata(key, value) VALUES ('settled-work-206-foreign', '1');")
        var before = SettledWork.shared.snapshot()
        try openAndClose(fixture)
        let companion = SettledWork.shared.since(before)[.ledgerWriteTransactions] ?? 0
        XCTAssertEqual(companion, 2, "an untracked write rebuilds the companion's rollup state and content revision")
        before = SettledWork.shared.snapshot()
        try openAndClose(fixture)
        XCTAssertNil(SettledWork.shared.since(before)[.ledgerWriteTransactions], "and then the ledger is settled")

        // Schema: the additive hourly tables are gone (an older ledger).
        try UsageFixtureHome.sql(URL(fileURLWithPath: ledgerPath(fixture)), "DROP TABLE usage_hour; DROP TABLE usage_hour_key;")
        before = SettledWork.shared.snapshot()
        let recreated = try UsageLedgerStore(path: ledgerPath(fixture))
        XCTAssertTrue(try recreated.hourlyTablesExist())
        recreated.close()
        XCTAssertEqual(SettledWork.shared.since(before)[.ledgerWriteTransactions], companion + 1,
                       "the tables are created again, in one transaction of their own")
        before = SettledWork.shared.snapshot()
        try openAndClose(fixture)
        XCTAssertNil(SettledWork.shared.since(before)[.ledgerWriteTransactions], "and then left alone")

        // Pricing: the ledger resolves against another registry version.
        let other = UsageLedgerPricingSnapshot(snapshotID: "other-snapshot", registryVersion: "other-version", rows: [])
        let writer = try UsageLedgerStore(path: ledgerPath(fixture))
        try writer.recordPricingSnapshot(other)
        writer.close()
        before = SettledWork.shared.snapshot()
        let reopened = try UsageLedgerStore(path: ledgerPath(fixture))
        XCTAssertEqual(SettledWork.shared.since(before)[.ledgerWriteTransactions], 1, "the shipped registry is recorded again")
        XCTAssertEqual(try reopened.metadataValue(forKey: UsageLedgerStore.pricingRegistryVersionKey),
                       PricingProvenance.current.registryVersion)
        reopened.close()
        before = SettledWork.shared.snapshot()
        try openAndClose(fixture)
        XCTAssertNil(SettledWork.shared.since(before)[.ledgerWriteTransactions])
    }

    // MARK: The Hermes scan's lineage

    private typealias Record = HermesSessionRules.SessionRecord

    private func record(_ id: String, profile: String = "alpha", source: String? = "telegram", parent: String? = nil,
                        startedAt: Date, lastActivityAt: Date? = nil, endReason: String? = nil,
                        delegated: Bool = false, tokens: Int = 10) -> Record {
        var made = Record(
            id: id, profileName: profile, title: nil, source: source, startedAt: startedAt, endedAt: nil,
            lastActivityAt: lastActivityAt, activityDescription: nil, parentSessionID: parent, model: nil, effort: nil,
            billingProvider: nil, billingBaseURL: nil, billingMode: nil, fallbackActive: nil, apiCallCount: 1,
            toolCallCount: 0, compactionCount: 0, inputTokens: tokens, outputTokens: 1, cacheReadTokens: 0,
            cacheWriteTokens: 0, estimatedCostUSD: nil)
        made.endReason = endReason
        made.carriesDelegationMarker = delegated
        made.messageCount = 2
        return made
    }

    /// Twelve live conversations, each three continuation segments long with
    /// four delegated children and four grandchildren: 132 records.
    private func conversations(_ tag: String, now: Date) -> [Record] {
        var records: [Record] = []
        for conversation in 0..<12 {
            let base = now.addingTimeInterval(-Double(3_600 - conversation * 60))
            var parent: String?
            for segment in 0..<3 {
                let id = "\(tag)-c\(conversation)-seg\(segment)"
                records.append(record(id, parent: parent, startedAt: base.addingTimeInterval(Double(segment * 10)),
                                      lastActivityAt: now.addingTimeInterval(-5),
                                      endReason: segment < 2 ? "compression" : nil))
                parent = id
            }
            for child in 0..<4 {
                let childID = "\(tag)-c\(conversation)-child\(child)"
                records.append(record(childID, source: "subagent", parent: "\(tag)-c\(conversation)-seg\(child % 3)",
                                      startedAt: base.addingTimeInterval(Double(40 + child)),
                                      lastActivityAt: now.addingTimeInterval(-20)))
                records.append(record(childID + "-grand", source: "subagent", parent: childID,
                                      startedAt: base.addingTimeInterval(Double(60 + child)),
                                      lastActivityAt: now.addingTimeInterval(-30)))
            }
        }
        return records
    }

    /// One Hermes scan's lineage calls, as the Mac makes them per profile:
    /// the rows, then per row `makeSession` (conversation records), the two
    /// `childSubagents` walks and the weekly ledger's activity check.
    @discardableResult
    private func scan(_ records: [Record], now: Date) -> Int {
        let rows = HermesSessionRules.profileRows(profileName: "alpha", gatewayRunning: true, sessions: records,
                                                  now: now, trackedProfiles: ["alpha"])
        for row in rows {
            guard let selected = row.sessionID else { continue }
            _ = HermesSessionRules.conversationRecords(selectedSessionID: selected, sessions: records)
            for _ in 0..<3 { _ = HermesSessionRules.subagentDescendants(selectedSessionID: selected, sessions: records) }
        }
        return rows.count
    }

    private func lineageWork(_ body: () -> Void) -> (resolves: Int, walks: Int) {
        let before = SettledWork.shared.snapshot()
        body()
        let delta = SettledWork.shared.since(before)
        return (delta[.lineageResolves] ?? 0, delta[.lineageDescendantWalks] ?? 0)
    }

    func testAnUnchangedRecordsArrayIsResolvedAndWalkedOnce() {
        let now = Date()
        let records = conversations(UUID().uuidString, now: now)
        var rows = 0
        let first = lineageWork { rows = scan(records, now: now) }
        XCTAssertEqual(rows, 12)
        XCTAssertEqual(first.resolves, 1, "one lineage resolution per records array")
        XCTAssertEqual(first.walks, 12, "one descendant walk per row (was 3 per row, each sorting every record per pass)")

        let settled = lineageWork {
            for tick in 1...20 { scan(records, now: now.addingTimeInterval(Double(tick) * 3)) }
        }
        XCTAssertEqual(settled.resolves, 0, "an unchanged array is never resolved again")
        XCTAssertEqual(settled.walks, 0)

        // The scan may rebuild an equal array (a retained generation): same answers.
        let rebuilt = records.map { $0 }
        XCTAssertEqual(lineageWork { scan(rebuilt, now: now) }.resolves, 0)
    }

    func testOneChangedRecordRecomputesThatArrayOnce() {
        let now = Date()
        var records = conversations(UUID().uuidString, now: now)
        scan(records, now: now)
        records[5].messageCount += 1
        let changed = lineageWork { scan(records, now: now) }
        XCTAssertEqual(changed.resolves, 1)
        XCTAssertEqual(changed.walks, 12)
        XCTAssertEqual(lineageWork { scan(records, now: now.addingTimeInterval(3)) }.resolves, 0)
    }

    // MARK: Same answers as the rules on main

    /// main's lineage walks, kept verbatim as the reference: each call
    /// resolves the profile and every descendant pass sorts all records.
    private enum Reference {
        static func representsTurn(_ source: String?) -> Bool {
            let normalized = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return normalized != "subagent" && normalized != "cron"
        }

        static func segmentIDs(_ selectedSessionID: String, _ sessions: [Record]) -> Set<String> {
            guard let selected = sessions.first(where: { $0.id == selectedSessionID }) else { return [] }
            if let group = HermesConversationRules.resolveUncached(profileName: selected.profileName, records: sessions)
                .first(where: { $0.segmentIDs.contains(selectedSessionID) && $0.isResolved }) {
                return group.segmentIDs
            }
            let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var ids: Set<String> = [selectedSessionID]
            var cursor = selected
            while let parentID = cursor.parentSessionID, let parent = byID[parentID],
                  parent.profileName == selected.profileName, !parent.countsAsDelegation,
                  representsTurn(parent.source), parent.endReason != "session_reset",
                  ids.insert(parentID).inserted { cursor = parent }
            return ids
        }

        static func descendants(_ selectedSessionID: String, _ sessions: [Record]) -> [Record] {
            let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard let selected = byId[selectedSessionID] else { return [] }
            var validParentIds = segmentIDs(selectedSessionID, sessions)
            var cursor = selected
            while let parentId = cursor.parentSessionID, !validParentIds.contains(parentId), let parent = byId[parentId],
                  parent.profileName == selected.profileName, representsTurn(parent.source), !parent.countsAsDelegation,
                  parent.endReason != "session_reset" {
                validParentIds.insert(parentId)
                cursor = parent
            }
            var descendants: [Record] = []
            var appended = Set<String>()
            var advanced = true
            while advanced {
                advanced = false
                for record in sessions.sorted(by: { $0.startedAt < $1.startedAt }) {
                    guard record.countsAsDelegation, record.profileName == selected.profileName,
                          let parentId = record.parentSessionID, validParentIds.contains(parentId),
                          appended.insert(record.id).inserted else { continue }
                    descendants.append(record)
                    validParentIds.insert(record.id)
                    advanced = true
                }
            }
            return descendants
        }

        static func conversation(_ selectedSessionID: String, _ sessions: [Record]) -> [Record] {
            let segments = segmentIDs(selectedSessionID, sessions)
            let children = Set(descendants(selectedSessionID, sessions).map(\.id))
            return sessions.filter { segments.contains($0.id) || children.contains($0.id) }
        }
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func groupShape(_ groups: [HermesConversationRules.Group]) -> [String] {
        groups.map { "\($0.rootID ?? "-")|\($0.current.id)|\($0.segmentIDs.sorted())|\($0.descendantIDs.sorted())" }
    }

    /// Random lineages: duplicates, cycles, missing parents, resets, two
    /// profiles, tied start times. The memoized rules answer exactly what
    /// main's rules answer, for every record and for an unknown id.
    func testMemoizedLineageAnswersEqualMainsRules() {
        var generator = SplitMix(state: 150)
        let sources: [String?] = ["telegram", "cli", "subagent", " Subagent ", "cron", "kanban", nil]
        let resets: [String?] = [nil, nil, "compression", "session_reset"]
        for trial in 0..<40 {
            let count = Int.random(in: 1...60, using: &generator)
            let start = Date(timeIntervalSince1970: 1_794_000_000)
            var records: [Record] = []
            for index in 0..<count {
                let id = Int.random(in: 0..<8, using: &generator) == 0 && index > 0
                    ? records[Int.random(in: 0..<index, using: &generator)].id
                    : "t\(trial)-r\(index)"
                let parent: String? = switch Int.random(in: 0..<5, using: &generator) {
                case 0: nil
                case 1: "t\(trial)-missing"
                default: "t\(trial)-r\(Int.random(in: 0..<count, using: &generator))"
                }
                records.append(record(id, profile: Bool.random(using: &generator) ? "alpha" : "beta",
                                      source: sources.randomElement(using: &generator)!, parent: parent,
                                      startedAt: start.addingTimeInterval(Double(Int.random(in: 0..<20, using: &generator))),
                                      endReason: resets.randomElement(using: &generator)!,
                                      delegated: Int.random(in: 0..<4, using: &generator) == 0))
            }
            for profile in ["alpha", "beta"] {
                XCTAssertEqual(groupShape(HermesConversationRules.resolve(profileName: profile, records: records)),
                               groupShape(HermesConversationRules.resolveUncached(profileName: profile, records: records)),
                               "trial \(trial) groups")
            }
            for selected in records.map(\.id) + ["t\(trial)-unknown"] {
                XCTAssertEqual(HermesSessionRules.conversationSegmentIDs(selectedSessionID: selected, sessions: records),
                               Reference.segmentIDs(selected, records), "trial \(trial) segments of \(selected)")
                XCTAssertEqual(HermesSessionRules.subagentDescendants(selectedSessionID: selected, sessions: records).map(\.id),
                               Reference.descendants(selected, records).map(\.id), "trial \(trial) descendants of \(selected)")
                XCTAssertEqual(HermesSessionRules.conversationRecords(selectedSessionID: selected, sessions: records),
                               Reference.conversation(selected, records), "trial \(trial) conversation of \(selected)")
            }
        }
    }

    /// Changed databases hand the scan a new array every time; the memo keeps
    /// a bounded number of them.
    func testTheLineageMemoStaysBounded() {
        let memo = HermesLineageMemo(maximumEntries: 4, maximumRecords: 300)
        let now = Date()
        for index in 0..<20 {
            _ = memo.lineage(for: conversations("bounded-\(index)", now: now))
        }
        XCTAssertEqual(memo.builds, 20)
        let last = conversations("bounded-19", now: now)
        _ = memo.lineage(for: last)
        XCTAssertEqual(memo.hits, 1, "the newest array is still held")
        _ = memo.lineage(for: conversations("bounded-0", now: now))
        XCTAssertEqual(memo.builds, 21, "the oldest was dropped (132 records each, 300 at most)")
    }
}
