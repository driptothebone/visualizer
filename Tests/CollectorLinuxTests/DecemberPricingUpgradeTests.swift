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

    private func openStore(_ name: String) throws -> UsageLedgerStore {
        let store = try UsageLedgerStore(path: ledgerPath(name))
        try store.registerInstallation(installationID: Self.installation, machineID: "upgrade-6-machine", createdAtMs: 1)
        return store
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
    private func seedLikeRelease(_ name: String, claude: URL? = nil, codex: URL? = nil) throws {
        let released = try Self.releasedSnapshot()
        let store = try openStore(name)
        try store.recordPricingSnapshot(released)
        drain(importer(claude: claude, codex: codex, pricing: released), store)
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
        var db: OpaquePointer?
        guard sqlite3_open_v2(ledgerPath(name), &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw XCTSkip("sqlite open failed")
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw XCTSkip("bad sql: \(sql)") }
        defer { sqlite3_finalize(statement) }
        var values: [Int64?] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            values.append(sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 0))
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
