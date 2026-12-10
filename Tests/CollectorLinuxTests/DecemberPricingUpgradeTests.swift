import ClaudeVisualizerCore
import Foundation
import SQLite3
import XCTest

/// PR #7 review (#6): a ledger written by the released app (v1.5.38's price
/// list), reopened by this build. The app's own stored estimates for a day
/// whose price changed follow the current list; everything else stays exactly
/// as stored. Uses only APIs the released Core already has, so every test here
/// fails on the reviewed head, where the stored estimates froze.
final class DecemberPricingUpgradeTests: XCTestCase {
    private static let installation = "upgrade-6-installation"
    private static let releasedSnapshotID = "b86f99ea406dc28d830085a722bccd57e5363ff9e473a8a4db9e99ec0fb23911"
    private static let codexThread = "01a0cd71-305c-7010-8c9e-94fa3ad70a06"
    private static let codexLongThread = "01a0cd71-305c-7010-8c9e-94fa3ad70a07"

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("upgrade-6-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - The released price list

    /// v1.5.38's rows, as its `PricingProvenance.current` persisted them.
    static func releasedSnapshot() throws -> UsageLedgerPricingSnapshot {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/linux-collector/released-pricing-v1.5.38.txt")
        let text = try String(contentsOf: url, encoding: .utf8)
        func rate(_ field: Substring) throws -> MicroUSDRatePerMillionTokens? {
            guard let value = Int64(field), value >= 0 else { return nil }
            return try MicroUSDRatePerMillionTokens(microUSDPerMillionTokens: value)
        }
        func number(_ field: Substring) -> Int64? { Int64(field).flatMap { $0 >= 0 ? $0 : nil } }
        var rows: [UsageLedgerPricingRow] = []
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: "|", omittingEmptySubsequences: false)
            guard f.count == 16, let input = try rate(f[5]), let output = try rate(f[6]),
                  let entryOrdinal = Int(f[2]), let matcherOrdinal = Int(f[3]) else {
                throw XCTSkip("malformed fixture line: \(line)")
            }
            rows.append(UsageLedgerPricingRow(
                provider: String(f[0]), entryID: String(f[1]), entryOrdinal: entryOrdinal,
                matcherOrdinal: matcherOrdinal, modelMatcher: String(f[4]), inputRate: input, outputRate: output,
                cacheReadRate: try rate(f[7]), cacheWriteRate: try rate(f[8]), reasoningRate: try rate(f[9]),
                longContextThresholdTokens: number(f[10]), longContextInputMultiplierMicroUnits: number(f[11]),
                longContextOutputMultiplierMicroUnits: number(f[12]), contextWindowLimitTokens: number(f[13]),
                sourceURL: String(f[14]), verifiedDate: String(f[15])
            ))
        }
        return PricingProvenance.makeSnapshot(rows: rows)
    }

    func testTheFixtureIsTheReleasedPriceList() throws {
        let released = try Self.releasedSnapshot()
        XCTAssertEqual(released.snapshotID, Self.releasedSnapshotID, "the fixture reproduces v1.5.38's snapshot exactly")
        XCTAssertNotEqual(released.snapshotID, PricingProvenance.current.snapshotID)
        XCTAssertEqual(released.entry(provider: "openAI", model: "gpt-5.6-sol")?.inputRate.microUSDPerMillionTokens,
                       4_000_000, "released: the promotional Sol rate on every day")
        XCTAssertEqual(released.entry(provider: "claude", model: "claude-mythos-5-2")?.entryID, "claude.mythos",
                       "released: Mythos 5.2 matched the Mythos 5 row")
    }

    // MARK: - Helpers

    private func ledgerPath(_ name: String) -> String { root.appendingPathComponent(name).path }

    /// Opens `name` the way the lanes do: this computer's installation is the
    /// pinned local one.
    private func openStore(_ name: String) throws -> UsageLedgerStore {
        let store = try UsageLedgerStore(path: ledgerPath(name))
        _ = try store.adoptLocalInstallation(proposedInstallationID: Self.installation, machineID: "upgrade-6-machine",
                                             createdAtMs: 1)
        return store
    }

    /// A private folder under the test root (ledger folders must not be
    /// group-writable).
    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func importer(claude: URL? = nil, codex: URL? = nil,
                          pricing: UsageLedgerPricingSnapshot = PricingProvenance.current) -> CLILedgerImporter {
        var configuration = CLILedgerImporter.Configuration(
            claudeProjectsRoot: claude, codexSessionsRoot: codex, installationID: Self.installation
        )
        configuration.pricing = pricing
        return CLILedgerImporter(configuration: configuration)
    }

    @discardableResult
    private func drain(_ importer: CLILedgerImporter, _ store: UsageLedgerStore) -> CLILedgerRoundOutcome {
        var total = CLILedgerRoundOutcome()
        for _ in 0..<1_000 {
            let outcome = importer.runRound(store: store, nowMs: 1_800_000_000_000)
            total.filesCommitted += outcome.filesCommitted
            total.factsWritten += outcome.factsWritten
            total.failedFiles += outcome.failedFiles
            if !outcome.hasBacklog { break }
        }
        XCTAssertEqual(total.failedFiles, 0)
        return total
    }

    /// Seeds `name` exactly as the released app leaves it: its price list
    /// recorded, the transcript imported and priced under it (facts, cursors,
    /// hours). This build's open records a basis the released app never wrote;
    /// it is removed so the reopen meets the released ledger.
    private func seedLikeRelease(_ name: String, claude: URL? = nil, codex: URL? = nil,
                                 alsoHolding extra: (UsageLedgerStore) throws -> Void = { _ in }) throws {
        let released = try Self.releasedSnapshot()
        let store = try openStore(name)
        try store.recordPricingSnapshot(released)
        drain(importer(claude: claude, codex: codex, pricing: released), store)
        try extra(store)
        store.close()
        try execute(name, "DELETE FROM ledger_metadata WHERE key = 'estimate_basis';")
    }

    private func execute(_ name: String, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(ledgerPath(name), &db) == SQLITE_OK else { throw XCTSkip("sqlite open failed") }
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
    }

    /// One integer per row of `sql`'s first column.
    private func integers(_ name: String, _ sql: String) throws -> [Int64?] {
        try rows(name, sql).map { $0.first ?? nil }
    }

    /// Every row of `sql`, as integers (text columns read as nil).
    private func rows(_ name: String, _ sql: String) throws -> [[Int64?]] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(ledgerPath(name), &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw XCTSkip("sqlite open failed")
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw XCTSkip("bad sql: \(sql)") }
        defer { sqlite3_finalize(statement) }
        var values: [[Int64?]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            values.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_type(statement, column) == SQLITE_INTEGER ? sqlite3_column_int64(statement, column) : nil
            })
        }
        return values
    }

    private struct Day: Equatable, CustomStringConvertible {
        var stored: Int64
        var factsWithEstimate: Int
        var counts: UsageLedgerCounts
        var description: String { "stored=\(stored) withEstimate=\(factsWithEstimate)" }
    }

    /// Per day: the stored API-equivalent of `source` (what every view shows
    /// first), how many facts carry one, and the counters.
    private func days(_ store: UsageLedgerStore, _ source: String, kind: MoneyKind = .subscriptionAPIEquivalent)
        throws -> [String: Day] {
        let result = try store.query(
            UsageLedgerFilter(grain: .day, periodFrom: "2026-11-01", periodTo: "2026-12-31", measurementSources: [source]),
            grouping: [.day], limit: 100
        )
        var days: [String: Day] = [:]
        for aggregate in result.aggregates {
            let amount: MicroUSD
            switch kind {
            case .actualAPI: amount = aggregate.money.actualAPI
            case .estimatedAPI: amount = aggregate.money.estimatedAPI
            case .subscriptionAPIEquivalent: amount = aggregate.money.subscriptionAPIEquivalent
            default: amount = aggregate.money.sourceReportedUnknown
            }
            days[aggregate.groupKey[0] ?? "-"] = Day(stored: amount.value, factsWithEstimate: aggregate.money.factCounts[kind] ?? 0,
                                                     counts: aggregate.counters)
        }
        return days
    }

    // MARK: - Codex: GPT-5.6 Sol after its promotion

    private func codexLines(calls: [(at: String, input: Int, output: Int)], thread: String,
                            withMeta: Bool) -> [[String: Any]] {
        var lines: [[String: Any]] = []
        if withMeta {
            lines.append(["timestamp": calls[0].at, "type": "session_meta", "payload": ["id": thread, "cwd": "/work/sol"]])
            lines.append(["timestamp": calls[0].at, "type": "turn_context", "payload": ["model": "gpt-5.6-sol", "cwd": "/work/sol"]])
        }
        for call in calls {
            lines.append(["timestamp": call.at, "type": "event_msg", "payload": [
                "type": "token_count",
                "info": ["total_token_usage": [
                    "input_tokens": call.input, "cached_input_tokens": 0, "output_tokens": call.output,
                    "total_tokens": call.input + call.output,
                ]],
            ]])
        }
        return lines
    }

    private func write(_ lines: [[String: Any]], to url: URL, append: Bool = false) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = try lines.map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) + "\n"
        }.joined()
        if append {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        } else {
            try Data(text.utf8).write(to: url)
        }
    }

    private func rollout(_ sessions: URL, _ thread: String) -> URL {
        sessions.appendingPathComponent("2026/11/30/rollout-2026-11-30T12-00-00-\(thread).jsonl")
    }

    /// 200K input + 10K output per call: $1.00 promotional, $1.30 list.
    private let firstTwoCalls: [(at: String, input: Int, output: Int)] = [
        ("2026-11-30T11:00:00.000Z", 200_000, 10_000),
        ("2026-12-01T11:00:00.000Z", 400_000, 20_000),
    ]
    private let thirdCall: [(at: String, input: Int, output: Int)] = [("2026-12-01T11:30:00.000Z", 600_000, 30_000)]

    func testCodexSolStoredUnderThePromotionReachesTheListRateAfterUpgrade() throws {
        let sessions = root.appendingPathComponent("codex-sessions")
        let file = rollout(sessions, Self.codexThread)
        try write(codexLines(calls: firstTwoCalls, thread: Self.codexThread, withMeta: true), to: file)
        let source = CLILedgerMeasurementSource.codexCLI

        try seedLikeRelease("upgraded.sqlite", codex: sessions)
        let releasedStore = try UsageLedgerStore.openReadOnly(path: ledgerPath("upgraded.sqlite"))
        let asReleased = try days(releasedStore, source)
        releasedStore.close()
        XCTAssertEqual(asReleased["2026-11-30"]?.stored, 1_000_000)
        XCTAssertEqual(asReleased["2026-12-01"]?.stored, 1_000_000, "the released app priced 1 Dec at the promotion")

        // Reopen with this build: before any new usage.
        var store = try openStore("upgraded.sqlite")
        var after = try days(store, source)
        XCTAssertEqual(after["2026-11-30"]?.stored, 1_000_000, "30 Nov keeps the promotional rate")
        XCTAssertEqual(after["2026-12-01"]?.stored, 1_300_000, "1 Dec follows the list rate")
        drain(importer(codex: sessions), store)
        XCTAssertEqual(try days(store, source)["2026-12-01"]?.stored, 1_300_000, "an idle round changes nothing")

        // A second 1 Dec request accrues onto the corrected amount.
        try write(codexLines(calls: thirdCall, thread: Self.codexThread, withMeta: false), to: file, append: true)
        drain(importer(codex: sessions), store)
        after = try days(store, source)
        XCTAssertEqual(after["2026-11-30"]?.stored, 1_000_000)
        XCTAssertEqual(after["2026-12-01"]?.stored, 2_600_000, "$1.30 + $1.30, never $1.00 + $1.30")
        store.close()

        // A second open and round count nothing twice.
        store = try openStore("upgraded.sqlite")
        drain(importer(codex: sessions), store)
        let upgraded = try days(store, source)
        store.close()
        XCTAssertEqual(upgraded["2026-12-01"]?.stored, 2_600_000)

        // A fresh import of the same transcript agrees day by day.
        let fresh = try openStore("fresh.sqlite")
        defer { fresh.close() }
        drain(importer(codex: sessions), fresh)
        let freshDays = try days(fresh, source)
        XCTAssertEqual(freshDays["2026-11-30"]?.stored, 1_000_000)
        XCTAssertEqual(freshDays["2026-12-01"]?.stored, 2_600_000)
        XCTAssertEqual(upgraded, freshDays, "the upgraded ledger equals a fresh import, counts and money")

        // The hours still add up to the days.
        for (name, day) in [("upgraded.sqlite", "2026-12-01"), ("fresh.sqlite", "2026-12-01")] {
            let hourly = try integers(name, """
                SELECT coalesce(sum(h.api_price_micros), 0) FROM usage_hour h JOIN usage_hour_key k ON k.key_id = h.key_id
                WHERE k.measurement_source = '\(source)' AND h.hour >= \(Self.utcHour(day, 0)) AND h.hour < \(Self.utcHour(day, 24));
                """)
            XCTAssertEqual(hourly.first ?? nil, 2_600_000, "\(name): the day's hours carry the day's estimate")
        }
    }

    /// The UTC hour index (hours since the epoch) of `hour` o'clock UTC on
    /// `day`; the test's timestamps sit well inside a UTC day.
    private static func utcHour(_ day: String, _ hour: Int) -> Int64 {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: hour))!
        return Int64(date.timeIntervalSince1970) / 3600
    }

    /// A day with a >272K request was priced with a long-context share the
    /// stored counts do not keep. It cannot be repriced exactly, so the app's
    /// estimate is dropped: the read path shows its flagged published-base
    /// estimate (tier unknown), and later reads never add a partial sum.
    func testCodexDayWithALongContextRequestIsNotRepricedFromAGuess() throws {
        let sessions = root.appendingPathComponent("codex-long")
        let file = rollout(sessions, Self.codexLongThread)
        try write(codexLines(calls: [
            ("2026-12-02T11:00:00.000Z", 300_000, 1_000),
            ("2026-12-02T11:10:00.000Z", 310_000, 2_000),
        ], thread: Self.codexLongThread, withMeta: true), to: file)
        let source = CLILedgerMeasurementSource.codexCLI
        try seedLikeRelease("long.sqlite", codex: sessions)

        let store = try openStore("long.sqlite")
        defer { store.close() }
        var day = try XCTUnwrap(try days(store, source)["2026-12-02"])
        XCTAssertEqual(day.factsWithEstimate, 0, "no confident number for an unknowable long-context share")
        XCTAssertEqual(day.stored, 0)
        let shown = UsagePricingResolution.apiEquivalent(provider: "openai", billing: .subscriptionIncluded,
                                                         model: "gpt-5.6-sol", counts: day.counts, on: .day("2026-12-02"))
        XCTAssertEqual(shown?.contextTierUnknown, true, "the read path flags the tier as unknown")
        XCTAssertNotNil(shown?.amount)

        try write(codexLines(calls: [("2026-12-02T11:20:00.000Z", 320_000, 3_000)], thread: Self.codexLongThread,
                             withMeta: false), to: file, append: true)
        drain(importer(codex: sessions), store)
        day = try XCTUnwrap(try days(store, source)["2026-12-02"])
        XCTAssertEqual(day.counts.apiCallCount, 3, "the new request is counted")
        XCTAssertEqual(day.factsWithEstimate, 0, "and never priced onto a missing estimate as a partial sum")

        // PR #7 lead plan: the long-context hour cannot be repriced from its
        // own counts either. It carries no estimate; its tokens stay, and the
        // day's amount shows as not placed by hour.
        let hour = try rows("long.sqlite", hourSQL(source, "2026-12-02",
                                                   columns: "sum(h.input_tokens), sum(h.subscription_micros), sum(h.api_price_micros)"))
        XCTAssertEqual(hour.first?[0], 320_000, "the hour keeps its counts (cumulative 300K, 310K, 320K)")
        XCTAssertEqual(hour.first?[1], 0, "no estimate in the long-context hour")
        XCTAssertEqual(hour.first?[2], 0)
    }

    // MARK: - PR #7 lead plan (review 2)

    private static let solThreadA = "01a0cd71-305c-7010-8c9e-94fa3ad70a08"
    private static let solThreadB = "01a0cd71-305c-7010-8c9e-94fa3ad70a09"

    /// Two Sol sessions on 1 December in different hours with different
    /// input/output mixes: A at 09:00 UTC, 200K in + 1K out ($0.82
    /// promotional, $1.03 list); B at 15:00 UTC, 2K in + 100K out ($2.008
    /// promotional, $3.01 list). The day: $2.828 promotional, $4.04 list.
    private func writeTwoSolSessions(_ sessions: URL) throws {
        try write(codexLines(calls: [("2026-12-01T09:00:00.000Z", 200_000, 1_000)], thread: Self.solThreadA, withMeta: true),
                  to: rollout(sessions, Self.solThreadA))
        try write(codexLines(calls: [("2026-12-01T15:00:00.000Z", 2_000, 100_000)], thread: Self.solThreadB, withMeta: true),
                  to: rollout(sessions, Self.solThreadB))
    }

    /// SQL over the hour rows of `source` on `day` (a UTC day; the test's
    /// hours sit well inside it).
    private func hourSQL(_ source: String, _ day: String, columns: String, perHour: Bool = false) -> String {
        "SELECT \(perHour ? "h.hour, " : "")\(columns) FROM usage_hour h JOIN usage_hour_key k ON k.key_id = h.key_id "
            + "WHERE k.measurement_source = '\(source)' AND h.hour >= \(Self.utcHour(day, 0)) "
            + "AND h.hour < \(Self.utcHour(day, 24))\(perHour ? " GROUP BY h.hour ORDER BY h.hour" : "");"
    }

    /// The stored API-equivalent of this computer's own facts on `day`.
    private func localTotal(_ name: String, _ day: String) throws -> Int64? {
        try integers(name, """
            SELECT coalesce(sum(m.amount_micro_usd), 0) FROM usage_money m JOIN usage_fact f ON f.fact_id = m.fact_id
            WHERE f.installation_id = '\(Self.installation)' AND f.day_key = '\(day)' AND m.kind = 'subscriptionAPIEquivalent';
            """).first ?? nil
    }

    private func gate(_ name: String) throws -> [Int64?] {
        try integers(name, "SELECT count(*) FROM ledger_metadata WHERE key = 'estimate_basis' AND value = '\(PricingProvenance.current.snapshotID)';")
    }

    /// Review 2, finding 1: another computer's imported fact, whose day key
    /// is not a valid day of its source instant in this computer's zone, is
    /// never a candidate, so it cannot stop this computer's own correction.
    func testAnImportedFactFromAnotherZoneNeverBlocksTheLocalCorrection() throws {
        let sessions = root.appendingPathComponent("codex-zone")
        try writeTwoSolSessions(sessions)
        // As a dropped-folder import from another zone leaves it: that
        // computer's day key (1 December) for an instant that is 2 December
        // here, priced by that computer under the released list.
        let other = "upgrade-6-other-zone"
        let instant = try XCTUnwrap(AccountingCalendar.date(fromDayKey: "2026-12-02")).timeIntervalSince1970 * 1000 + 43_200_000
        try seedLikeRelease("zone.sqlite", codex: sessions) { store in
            try store.registerInstallation(installationID: other, machineID: "upgrade-6-other-machine", createdAtMs: 1)
            _ = try store.apply(facts: [UsageLedgerFact(
                installationID: other, measurementSource: CLILedgerMeasurementSource.codexCLI, sourceEventID: "imported-zone",
                sourceRevision: 0, harness: .codexCLI, provider: "openai", model: "gpt-5.6-sol",
                billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-12-02",
                counts: UsageLedgerCounts(totalTokens: 210_000, inputTokens: 200_000, cacheReadTokens: 0, cacheWriteTokens: 0,
                                          outputTokens: 10_000, apiCallCount: 1),
                money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1_000_000))],
                pricingSnapshotID: Self.releasedSnapshotID, sourceAtMs: Int64(instant), observedAtMs: Int64(instant)
            )])
        }
        try execute("zone.sqlite", "UPDATE usage_fact SET day_key = '2026-12-01' WHERE installation_id = '\(other)';")
        XCTAssertEqual(try localTotal("zone.sqlite", "2026-12-01"), 2_828_000, "precondition: as 1.5.38 priced it")

        try openStore("zone.sqlite").close()
        XCTAssertEqual(try localTotal("zone.sqlite", "2026-12-01"), 4_040_000, "this computer's own usage follows the list")
        XCTAssertEqual(try gate("zone.sqlite"), [1], "the check finished and recorded its price list")
        let imported = try rows("zone.sqlite", """
            SELECT m.amount_micro_usd, f.source_revision, f.pricing_snapshot_id = '\(Self.releasedSnapshotID)'
            FROM usage_fact f JOIN usage_money m ON m.fact_id = f.fact_id WHERE f.installation_id = '\(other)';
            """)
        XCTAssertEqual(imported, [[1_000_000, 0, 1]], "the other computer's fact keeps its own numbers (#9)")
    }

    /// Review 2, finding 2 (moved to #9 by lead decision): a copied ledger
    /// imports the other computer's numbers exactly as origin/main does. Its
    /// estimate and price-list stamp are carried over unchanged.
    func testACopiedLedgerImportCarriesTheOtherComputersNumbersUnchanged() throws {
        let sessions = root.appendingPathComponent("codex-copied")
        try write(codexLines(calls: firstTwoCalls, thread: Self.codexThread, withMeta: true), to: rollout(sessions, Self.codexThread))
        let dropped = try folder("imports/other-computer")
        let released = try Self.releasedSnapshot()
        // The other computer's ledger, as 1.5.38 leaves it.
        let source = try UsageLedgerStore(path: dropped.appendingPathComponent("usage-ledger.db").path)
        _ = try source.adoptLocalInstallation(proposedInstallationID: "upgrade-6-copied", machineID: "upgrade-6-copied-machine",
                                              createdAtMs: 1)
        try source.recordPricingSnapshot(released)
        var configuration = CLILedgerImporter.Configuration(claudeProjectsRoot: nil, codexSessionsRoot: sessions,
                                                            installationID: "upgrade-6-copied")
        configuration.pricing = released
        drain(CLILedgerImporter(configuration: configuration), source)
        source.close()

        // This computer also ran 1.5.38, so it holds the released list.
        let store = try openStore("receiver.sqlite")
        defer { store.close() }
        try store.recordPricingSnapshot(released)
        let plan = try UsageLedgerMachineImport.plan(folder: dropped, store: store, localArchiveRoot: nil,
                                                     localMachineID: "upgrade-6-machine", nowMs: 1_800_000_000_000)
        let codex = plan.facts.filter { $0.measurementSource == CLILedgerMeasurementSource.codexCLI }
            .sorted { ($0.dayKey ?? "") < ($1.dayKey ?? "") }
        XCTAssertEqual(codex.map(\.dayKey), ["2026-11-30", "2026-12-01"])
        XCTAssertEqual(codex.map { $0.money.map(\.amount.value) }, [[1_000_000], [1_000_000]],
                       "the copied estimates are that computer's own numbers")
        XCTAssertEqual(codex.map(\.pricingSnapshotID), [Self.releasedSnapshotID, Self.releasedSnapshotID])
    }

    /// Review 2, finding 3: a backup made by 1.5.38 and imported after this
    /// computer already ran the check clears that check in the same
    /// transaction, so the next writable open corrects the restored facts.
    func testABackupImportedAfterTheCheckIsCorrectedOnTheNextOpen() throws {
        let sessions = root.appendingPathComponent("codex-backup")
        try writeTwoSolSessions(sessions)
        _ = try folder("released")
        try seedLikeRelease("released/usage-ledger.db", codex: sessions)
        let backup = root.appendingPathComponent("usage.visualizerbackup")
        try UsageLedgerBackup.download(from: root.appendingPathComponent("released"), to: backup, machineLabel: "fixture")

        _ = try folder("receiver")
        try openStore("receiver/usage-ledger.db").close()
        XCTAssertEqual(try gate("receiver/usage-ledger.db"), [1], "precondition: the receiver already ran the check")
        XCTAssertGreaterThan(try UsageLedgerBackup.importBackup(backup, into: root.appendingPathComponent("receiver")), 0)
        XCTAssertEqual(try localTotal("receiver/usage-ledger.db", "2026-12-01"), 2_828_000, "the backup's 1.5.38 amounts")
        XCTAssertEqual(try gate("receiver/usage-ledger.db"), [0], "the import cleared the check with the merge")

        try openStore("receiver/usage-ledger.db").close()
        XCTAssertEqual(try localTotal("receiver/usage-ledger.db", "2026-12-01"), 4_040_000)
        XCTAssertEqual(try gate("receiver/usage-ledger.db"), [1])
    }

    /// Review 2, finding 4: each hour is repriced from its own counts, never
    /// spread by dollar weight. The upgraded hours equal a clean import's.
    func testHoursAreRepricedFromTheirOwnCounts() throws {
        let sessions = root.appendingPathComponent("codex-hours")
        try writeTwoSolSessions(sessions)
        let source = CLILedgerMeasurementSource.codexCLI
        try seedLikeRelease("hours.sqlite", codex: sessions)
        let perHour = hourSQL(source, "2026-12-01", columns: "sum(h.subscription_micros), sum(h.api_price_micros)", perHour: true)
        let a = Self.utcHour("2026-12-01", 9), b = Self.utcHour("2026-12-01", 15)
        XCTAssertEqual(try rows("hours.sqlite", perHour), [[a, 820_000, 820_000], [b, 2_008_000, 2_008_000]],
                       "precondition: the hours as 1.5.38 priced them")

        try openStore("hours.sqlite").close()
        XCTAssertEqual(try localTotal("hours.sqlite", "2026-12-01"), 4_040_000)
        let upgraded = try rows("hours.sqlite", perHour)
        XCTAssertEqual(upgraded, [[a, 1_030_000, 1_030_000], [b, 3_010_000, 3_010_000]])

        let fresh = try openStore("hours-fresh.sqlite")
        drain(importer(codex: sessions), fresh)
        fresh.close()
        XCTAssertEqual(try localTotal("hours-fresh.sqlite", "2026-12-01"), 4_040_000)
        XCTAssertEqual(upgraded, try rows("hours-fresh.sqlite", perHour), "equal to a clean import, hour by hour")
        let counts = hourSQL(source, "2026-12-01", columns: "sum(h.input_tokens), sum(h.output_tokens), sum(h.api_calls)", perHour: true)
        XCTAssertEqual(try rows("hours.sqlite", counts), try rows("hours-fresh.sqlite", counts), "counts never change")
    }

    // MARK: - Claude Code: Mythos 5.2 under the old matcher

    private func claudeLine(id: String, model: String, at: String, input: Int, output: Int) -> [String: Any] {
        ["type": "assistant", "timestamp": at, "cwd": "/work/mythos", "sessionId": "sess-mythos",
         "message": ["id": id, "model": model, "role": "assistant", "type": "message",
                     "content": [["type": "text", "text": "ok"]],
                     "usage": ["input_tokens": input, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0,
                               "output_tokens": output]]]
    }

    func testClaudeCodeMythos52StoredUnderTheMythos5RowReachesItsOwnRate() throws {
        let projects = root.appendingPathComponent("claude-projects")
        let transcript = projects.appendingPathComponent("-work-mythos/sess-mythos.jsonl")
        try write([
            claudeLine(id: "msg_A", model: "claude-mythos-5-2", at: "2026-12-05T11:00:00.000Z", input: 100_000, output: 10_000),
            // Control: a model whose row did not change keeps its stored fact.
            claudeLine(id: "msg_O", model: "claude-opus-5-5", at: "2026-12-05T11:05:00.000Z", input: 1_000, output: 100),
        ], to: transcript)
        let source = CLILedgerMeasurementSource.claudeCode
        try seedLikeRelease("mythos.sqlite", claude: projects)
        let revisionsSQL = "SELECT source_revision FROM usage_fact WHERE measurement_source = '\(source)' AND model = 'claude-opus-5-5';"
        let opusBefore = try integers("mythos.sqlite", revisionsSQL)
        let snapshotSQL = "SELECT count(*) FROM usage_fact WHERE model = 'claude-opus-5-5' AND pricing_snapshot_id = '\(Self.releasedSnapshotID)';"
        XCTAssertEqual(try integers("mythos.sqlite", snapshotSQL), [1])

        func mythos(_ store: UsageLedgerStore) throws -> Int64? {
            let result = try store.query(
                UsageLedgerFilter(grain: .day, periodFrom: "2026-12-05", periodTo: "2026-12-05", measurementSources: [source]),
                grouping: [.model], limit: 10
            )
            return result.aggregates.first { $0.groupKey[0] == "claude-mythos-5-2" }?.money.subscriptionAPIEquivalent.value
        }
        let released = try UsageLedgerStore.openReadOnly(path: ledgerPath("mythos.sqlite"))
        XCTAssertEqual(try mythos(released), 1_500_000, "released: 100K × $10 + 10K × $50")
        released.close()

        let store = try openStore("mythos.sqlite")
        XCTAssertEqual(try mythos(store), 1_200_000, "100K × $8 + 10K × $40")
        try write([claudeLine(id: "msg_B", model: "claude-mythos-5-2", at: "2026-12-05T12:00:00.000Z",
                              input: 100_000, output: 10_000)], to: transcript, append: true)
        drain(importer(claude: projects), store)
        XCTAssertEqual(try mythos(store), 2_400_000)
        store.close()
        XCTAssertEqual(try integers("mythos.sqlite", revisionsSQL), opusBefore, "an unchanged row is never rewritten")
        XCTAssertEqual(try integers("mythos.sqlite", snapshotSQL), [1], "and keeps the price list it was priced under")

        let fresh = try openStore("mythos-fresh.sqlite")
        defer { fresh.close() }
        drain(importer(claude: projects), fresh)
        XCTAssertEqual(try mythos(fresh), 2_400_000, "equal to a fresh import")
    }

    // MARK: - Hermes and OpenCode, and source-reported money

    private func fact(_ source: String, harness: UsageHarness, event: String, provider: String, model: String,
                      billing: BillingClass, day: String, money: [UsageLedgerMoneyAmount], snapshot: String?) -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: Self.installation, measurementSource: source, sourceEventID: event, sourceRevision: 1,
            harness: harness, provider: provider, model: model, billingClass: billing, quality: .exactSourceRecorded,
            periodGrain: .day, dayKey: day,
            counts: UsageLedgerCounts(totalTokens: 170_000, inputTokens: 100_000, cacheReadTokens: 50_000,
                                      cacheWriteTokens: 10_000, outputTokens: 10_000, apiCallCount: 1),
            money: money, pricingSnapshotID: snapshot,
            sourceAtMs: Self.utcHour(day, 11) * 3_600_000, observedAtMs: Self.utcHour(day, 12) * 3_600_000
        )
    }

    func testHermesAndOpenCodeEstimatesFollowTheListAndSourceAmountsNeverMove() throws {
        let released = try Self.releasedSnapshot()
        var store = try openStore("routes.sqlite")
        try store.recordPricingSnapshot(released)
        let hermes = HermesLedgerMeasurementSource.sessions
        let opencode = OpenCodeLedgerMeasurementSource.messageUsage
        let moonshot = UsageBillingRouteRules.route(provider: "moonshot", baseURL: nil).billingClass
        let anthropic = UsageBillingRouteRules.route(provider: "anthropic", baseURL: nil).billingClass
        func usd(_ micros: Int64) throws -> MicroUSD { try MicroUSD(micros) }
        func kind(_ billing: BillingClass) -> MoneyKind {
            billing == .meteredAPI ? .estimatedAPI : .subscriptionAPIEquivalent
        }
        _ = try store.apply(facts: [
            // The app's own estimates under the released list: Kimi K3.1 Pro
            // priced as K3 (100K × 3 + 50K × 0.30 + 10K × 3 + 10K × 15 = $0.495),
            // Mythos 5.2 as Mythos 5 (100K × 10 + 50K × 1 + 10K × 12.50 + 10K × 50 = $1.675).
            fact(hermes, harness: .hermes, event: "hermes-k31", provider: "moonshot", model: "kimi-k3.1-pro",
                 billing: moonshot, day: "2026-12-03", money: [UsageLedgerMoneyAmount(kind: kind(moonshot), amount: try usd(495_000))],
                 snapshot: Self.releasedSnapshotID),
            fact(opencode, harness: .opencode, event: "opencode-m52", provider: "anthropic", model: "claude-mythos-5-2",
                 billing: anthropic, day: "2026-12-03",
                 money: [UsageLedgerMoneyAmount(kind: kind(anthropic), amount: try usd(1_675_000))], snapshot: Self.releasedSnapshotID),
            // Source-reported amounts (no price list): never replaced, zero included.
            fact(opencode, harness: .opencode, event: "opencode-source", provider: "anthropic", model: "claude-mythos-5-2",
                 billing: anthropic, day: "2026-12-04",
                 money: [UsageLedgerMoneyAmount(kind: kind(anthropic), amount: try usd(1_675_000))], snapshot: nil),
            fact(hermes, harness: .hermes, event: "hermes-zero", provider: "moonshot", model: "kimi-k3.1-pro",
                 billing: moonshot, day: "2026-12-04",
                 money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: try usd(0))], snapshot: nil),
        ])
        let releasedHermes = try days(store, hermes, kind: kind(moonshot))
        XCTAssertEqual(releasedHermes["2026-12-03"]?.stored, 495_000, "precondition: stored as the released app wrote it")
        store.close()
        try execute("routes.sqlite", "DELETE FROM ledger_metadata WHERE key = 'estimate_basis';")

        store = try openStore("routes.sqlite")
        defer { store.close() }
        let hermesDays = try days(store, hermes, kind: kind(moonshot))
        let opencodeDays = try days(store, opencode, kind: kind(anthropic))
        XCTAssertEqual(hermesDays["2026-12-03"]?.stored, 330_000, "Kimi K3.1 Pro at its own rates")
        XCTAssertEqual(opencodeDays["2026-12-03"]?.stored, 1_310_000, "Mythos 5.2 at its own rates")
        XCTAssertEqual(opencodeDays["2026-12-04"]?.stored, 1_675_000, "a source-reported amount never moves")
        let zero = try days(store, hermes, kind: .actualAPI)["2026-12-04"]
        XCTAssertEqual(zero?.stored, 0)
        XCTAssertEqual(zero?.factsWithEstimate, 1, "a source-reported zero stays a known zero")
        XCTAssertEqual(try days(store, hermes, kind: kind(moonshot))["2026-12-04"]?.factsWithEstimate ?? 0, 0,
                       "and gets no estimate beside it")
    }

    /// A read-only view of a released ledger never writes: it shows what is
    /// stored until a writable open corrects it.
    func testAReadOnlyOpenNeverRewrites() throws {
        let sessions = root.appendingPathComponent("codex-ro")
        try write(codexLines(calls: firstTwoCalls, thread: Self.codexThread, withMeta: true),
                  to: rollout(sessions, Self.codexThread))
        try seedLikeRelease("ro.sqlite", codex: sessions)
        let revisions = "SELECT sum(source_revision) FROM usage_fact;"
        let before = try integers("ro.sqlite", revisions)
        let readOnly = try UsageLedgerStore.openReadOnly(path: ledgerPath("ro.sqlite"))
        XCTAssertEqual(try days(readOnly, CLILedgerMeasurementSource.codexCLI)["2026-12-01"]?.stored, 1_000_000)
        readOnly.close()
        XCTAssertEqual(try integers("ro.sqlite", revisions), before)
        XCTAssertEqual(try integers("ro.sqlite", "SELECT count(*) FROM ledger_metadata WHERE key = 'estimate_basis';"), [0])
    }
}
