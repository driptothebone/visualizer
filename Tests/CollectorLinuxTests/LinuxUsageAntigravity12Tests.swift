@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
@testable import VisualizerCollectorKit
import XCTest

/// Issue #12: Antigravity token usage (T3 Code's Antigravity profiles and the
/// Antigravity CLI) into the ledger, with the billing route left unknown, and
/// each call in its own hour on Today and Yesterday. Every database here is a
/// synthetic fixture with hand-encoded protobuf; no real tool file is opened.
/// The ledger v8 migration has its own tests (`LedgerSchemaV8Tests`).
final class LinuxUsageAntigravity12Tests: XCTestCase {
    private var fixtures: [UsageFixtureHome] = []

    override func tearDown() {
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    private func home(now: Date = UsageFixtureHome.defaultNow) throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome(now: now)
        fixtures.append(fixture)
        return fixture
    }

    // MARK: Protobuf and conversation fixtures

    enum PB {
        static func varint(_ value: UInt64) -> [UInt8] {
            var value = value, out: [UInt8] = []
            repeat {
                let byte = UInt8(value & 0x7f)
                value >>= 7
                out.append(value == 0 ? byte : byte | 0x80)
            } while value != 0
            return out
        }
        static func int(_ field: Int, _ value: Int) -> [UInt8] { varint(UInt64(field << 3)) + varint(UInt64(value)) }
        static func bytes(_ field: Int, _ value: [UInt8]) -> [UInt8] {
            varint(UInt64(field << 3 | 2)) + varint(UInt64(value.count)) + value
        }
        static func text(_ field: Int, _ value: String) -> [UInt8] { bytes(field, Array(value.utf8)) }
    }

    /// A usage block; `modelID` is the call's own model id (field 1).
    static func usage(modelID: Int? = nil, input: Int, output: Int, cacheRead: Int = 0, cacheWrite: Int = 0,
                      thinking: Int = 0, response: String? = nil) -> [UInt8] {
        (modelID.map { PB.int(1, $0) } ?? [])
            + PB.int(2, input) + PB.int(3, output) + PB.int(4, cacheWrite) + PB.int(5, cacheRead) + PB.int(9, thinking)
            + (response.map { PB.text(11, $0) } ?? [])
    }

    static func timestamp(_ seconds: Int) -> [UInt8] { PB.int(1, seconds) + PB.int(2, 250_000_000) }

    /// A generation row: its name (19) and model id (3), its usage, its time
    /// (none when `at` is nil) and its retries.
    static func generation(model: String?, modelID: Int? = nil, at seconds: Int?, usage: [UInt8],
                           retries: [[UInt8]] = []) -> [UInt8] {
        var data = PB.bytes(4, usage)
        if let seconds { data += PB.bytes(9, PB.bytes(4, timestamp(seconds))) }
        if let model { data += PB.text(19, model) }
        if let modelID { data += PB.int(3, modelID) }
        for retry in retries { data += PB.bytes(17, PB.bytes(2, retry)) }
        return PB.bytes(1, data)
    }

    static func step(model: String?, at seconds: Int?, usage: [UInt8]) -> [UInt8] {
        var data: [UInt8] = []
        if let seconds { data += PB.bytes(8, timestamp(seconds)) }
        data += PB.bytes(9, usage)
        if let model { data += PB.bytes(24, PB.text(12, model)) }
        return data
    }

    static func hex(_ bytes: [UInt8]) -> String { "X'" + bytes.map { String(format: "%02X", $0) }.joined() + "'" }

    /// The table layout a real conversation database has (design check on
    /// #5): more tables and columns than the reader selects.
    static let realLayout = [
        "CREATE TABLE trajectory_meta (trajectory_id TEXT, cascade_id TEXT, trajectory_type INTEGER, source INTEGER)",
        "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB, extra TEXT)",
        "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER)",
        "CREATE TABLE executor_metadata (id INTEGER, data BLOB)",
        "CREATE TABLE parent_references (id TEXT)",
        "CREATE TABLE trajectory_metadata_blob (id INTEGER, data BLOB)",
        "CREATE TABLE battle_mode_infos (id INTEGER, data BLOB)",
    ]

    static let conversationA = "aaaaaaaa-0000-4000-8000-00000000000a"
    static let conversationB = "bbbbbbbb-0000-4000-8000-00000000000b"
    static let conversationC = "cccccccc-0000-4000-8000-00000000000c"
    static let at = Int(UsageFixtureHome.defaultNow.timeIntervalSince1970) - 600

    /// One conversation: a Neon call with a retry, a step repeating that call
    /// with a larger output, and a step without a response id.
    static func conversationRows(id: String, at: Int = LinuxUsageAntigravity12Tests.at) -> [String] {
        let first = generation(model: "Gemini 4 Neon (High)", at: at,
                               usage: usage(input: 1_000, output: 200, cacheRead: 4_000, thinking: 50, response: "resp-1"),
                               retries: [usage(input: 900, output: 100, response: "resp-2")])
        let repeated = step(model: "Gemini 4 Neon (High)", at: at + 5,
                            usage: usage(input: 1_000, output: 260, cacheRead: 4_000, thinking: 50, response: "resp-1"))
        let anonymous = step(model: nil, at: at + 6, usage: usage(input: 77, output: 7))
        return realLayout + [
            "INSERT INTO trajectory_meta VALUES ('\(id)', '\(id)', 1, 2)",
            "INSERT INTO gen_metadata VALUES (0, \(hex(first)), \(first.count))",
            "INSERT INTO steps VALUES (0, 15, 3, \(hex(repeated)), NULL, 'x'), (1, 15, 3, \(hex(anonymous)), NULL, NULL), (2, 9, 3, NULL, NULL, NULL)",
            "INSERT INTO executor_metadata VALUES (1, X'00')",
        ]
    }

    /// Only generation rows, numbered in order.
    static func generationRows(_ generations: [[UInt8]], id: String) -> [String] {
        realLayout + ["INSERT INTO trajectory_meta VALUES ('\(id)', '\(id)', 1, 2)"]
            + generations.enumerated().map { index, blob in
                "INSERT INTO gen_metadata VALUES (\(index), \(hex(blob)), \(blob.count))"
            }
    }

    @discardableResult
    private func conversationFile(_ folder: URL, _ id: String, wal: Bool = true, rows: [String]? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(id + ".db")
        try FixtureDatabases.create(file, wal: wal, rows ?? Self.conversationRows(id: id))
        return file
    }

    private func t3Profile(_ fixture: UsageFixtureHome, instance: String = "antigravity") -> URL {
        T3AntigravityInstances.stateDirectory(home: fixture.home)
            .appendingPathComponent("providers/antigravity/\(AntigravityRoots.t3ProfileKey(instanceID: instance))/antigravity-acp/conversations")
    }

    private func conversation(_ outcome: AntigravityConversationReader.Outcome,
                              file: StaticString = #filePath, line: UInt = #line) -> AntigravityConversation? {
        guard case .conversation(let value) = outcome else {
            XCTFail("expected a conversation, got \(outcome)", file: file, line: line)
            return nil
        }
        return value
    }

    private func collector(_ fixture: UsageFixtureHome) -> CollectorUsageLedger {
        CollectorUsageLedger(.init(dataDirectory: fixture.dataDirectory, environment: fixture.environment,
                                   homeURL: fixture.home, machineID: CollectorUsageLedgerTests.machineID,
                                   proposedInstallationID: CollectorUsageLedgerTests.installationID))
    }

    private func facts(_ ledger: CollectorUsageLedger) throws -> [UsageLedgerFact] {
        try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL)).facts.filter { $0.harness == .antigravity }
    }

    // MARK: Reader (fail closed, live-writer safe)

    func testProtobufReaderFailsClosed() throws {
        let good = PB.int(1, 5) + PB.text(2, "x") + [0x0d, 1, 2, 3, 4] // fixed32 skipped
        XCTAssertEqual(try AntigravityProtobuf.fields(good[...], wanted: [1, 2]),
                       [1: [.varint(5)], 2: [.bytes(Array("x".utf8))]])
        for bad: [UInt8] in [[0x0b], [0x12, 0x05, 0x41], [0x00, 0x01], [0x08], [0x0d, 1, 2], [0x0f, 0]] {
            XCTAssertThrowsError(try AntigravityProtobuf.fields(bad[...], wanted: [1, 2]), "\(bad)")
        }
    }

    func testRealLayoutReadsOnceWithoutTouchingTheFolder() throws {
        let fixture = try home()
        let folder = fixture.root.appendingPathComponent("conversations")
        let file = try conversationFile(folder, Self.conversationA)
        let before = FixtureDatabases.folderStamps(folder)
        XCTAssertEqual(Set(before.keys), [Self.conversationA + ".db"], "a cleanly closed WAL database, no sidecars")
        let read = try XCTUnwrap(conversation(AntigravityConversationReader.read(fileURL: file)))
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), before, "no new file, no changed byte")

        XCTAssertEqual(read.id, Self.conversationA)
        // resp-1 (generation + step merged: larger output wins), resp-2 (its
        // retry). The step without a response id repeats a call: not counted.
        XCTAssertEqual(read.records.map(\.key), ["r11:resp-1", "r11:resp-2"])
        let first = read.records[0]
        XCTAssertEqual([first.inputTokens, first.cacheReadTokens, first.cacheWriteTokens, first.outputTokens, first.reasoningTokens],
                       [1_000, 4_000, 0, 260, 50])
        XCTAssertEqual(first.model, "gemini-4-neon-high")
        XCTAssertEqual(first.timestampMs, Int64(Self.at) * 1000 + 250)
        XCTAssertEqual(read.records[1].outputTokens, 100)
    }

    func testALiveWriterIsReadWithoutNewFiles() throws {
        let fixture = try home()
        let folder = fixture.root.appendingPathComponent("conversations")
        let file = try conversationFile(folder, Self.conversationA)
        let writer = try FixtureDatabases.Writer(file)
        defer { writer.close() }
        try writer.execute(["INSERT INTO parent_references VALUES ('p')"])
        let before = FixtureDatabases.folderStamps(folder)
        XCTAssertEqual(before.count, 3, "the writer holds -wal and -shm")
        XCTAssertEqual(conversation(AntigravityConversationReader.read(fileURL: file))?.records.count, 2)
        XCTAssertEqual(Set(FixtureDatabases.folderStamps(folder).keys), Set(before.keys))
    }

    func testAnUnexpectedFileStaysUnknown() throws {
        let fixture = try home()
        let folder = fixture.root.appendingPathComponent("conversations")
        func outcome(_ id: String, _ rows: [String]) throws -> AntigravityConversationReader.Outcome {
            AntigravityConversationReader.read(fileURL: try conversationFile(folder, id, rows: rows))
        }
        let ids = (1...6).map { String(format: "cccccccc-0000-4000-8000-%012d", $0) }
        // A required column is missing.
        XCTAssertEqual(try outcome(ids[0], ["CREATE TABLE gen_metadata (idx INTEGER, payload BLOB)"]), .unreadable)
        // The file's own metadata names another conversation.
        XCTAssertEqual(try outcome(ids[1], Self.conversationRows(id: Self.conversationB)), .unreadable)
        // A blob that is not protobuf.
        XCTAssertEqual(try outcome(ids[2], ["CREATE TABLE gen_metadata (idx INTEGER, data BLOB)",
                                            "INSERT INTO gen_metadata VALUES (0, X'0B0C')"]), .unreadable)
        // No conversation tables at all (agy's summary index).
        XCTAssertEqual(try outcome(ids[3], ["CREATE TABLE summaries (id TEXT)"]), .notConversation)
        // Steps alone are the calls when no generation row exists.
        let lone = Self.step(model: "gemini-4-neon", at: Self.at, usage: Self.usage(input: 10, output: 2))
        let steps = try XCTUnwrap(conversation(try outcome(ids[4], [
            "CREATE TABLE steps (idx INTEGER, metadata BLOB)",
            "INSERT INTO steps VALUES (0, \(Self.hex(lone))), (1, \(Self.hex(lone)))",
        ])))
        XCTAssertEqual(steps.records.map(\.key), ["s:0:0", "s:1:0"])
        // A name that is not a conversation id is never opened.
        XCTAssertEqual(AntigravityConversationReader.read(fileURL: folder.appendingPathComponent("conversation_summaries.db")), .unreadable)
        XCTAssertEqual(AntigravityRoots.conversationFiles(in: folder).map(\.lastPathComponent).sorted(),
                       ids.prefix(5).map { $0 + ".db" }.sorted())
    }

    func testARetryTakesOnlyANameThisFileRecordsForItsOwnModelID() throws {
        let fixture = try home()
        let folder = fixture.root.appendingPathComponent("conversations", isDirectory: true)
        let neon = Self.generation(model: "Gemini 4 Neon", modelID: 101, at: Self.at,
                                   usage: Self.usage(modelID: 101, input: 10, output: 1, response: "a"),
                                   retries: [Self.usage(modelID: 202, input: 10, output: 2, response: "b"),
                                             Self.usage(input: 10, output: 3, response: "c")])
        func models(_ extra: [[UInt8]], id: String) throws -> [String: String?] {
            let file = try conversationFile(folder, id, rows: Self.generationRows([neon] + extra, id: id))
            let read = try XCTUnwrap(conversation(AntigravityConversationReader.read(fileURL: file)))
            return Dictionary(uniqueKeysWithValues: read.records.map { ($0.key, $0.model) })
        }
        // The retry's id is named by another row of the same file: that name.
        let named = try models([Self.generation(model: "gemini-3.5-flash-lite", modelID: 202, at: Self.at + 1,
                                                usage: Self.usage(modelID: 202, input: 5, output: 4, response: "d"))],
                               id: "eeeeeeee-0000-4000-8000-000000000001")
        XCTAssertEqual(named["r11:a"], "gemini-4-neon")
        XCTAssertEqual(named["r11:b"], "gemini-3.5-flash-lite")
        XCTAssertEqual(named["r11:c"], "gemini-4-neon", "a retry without its own id is the entry's call")
        // Two names for one id: none.
        let conflicting = try models([
            Self.generation(model: "gemini-3.5-flash-lite", modelID: 202, at: Self.at + 1,
                            usage: Self.usage(modelID: 202, input: 5, output: 4, response: "d")),
            Self.generation(model: "gemini-4-carbon", modelID: 202, at: Self.at + 2,
                            usage: Self.usage(modelID: 202, input: 5, output: 5, response: "e")),
        ], id: "eeeeeeee-0000-4000-8000-000000000002")
        XCTAssertEqual(conflicting["r11:b"], .some(nil))
        XCTAssertEqual(conflicting["r11:d"], "gemini-3.5-flash-lite", "a row's own name still labels its own call")
        // Not named anywhere: unknown.
        XCTAssertEqual(try models([], id: "eeeeeeee-0000-4000-8000-000000000003")["r11:b"], .some(nil))
    }

    // MARK: Ledger: each call once, billing unknown

    /// Real ingestion through the collector's ledger round and its published
    /// facts: one conversation reached from a T3 profile, from a linked second
    /// T3 profile and from the CLI's folder counts once (under T3); the CLI's
    /// own conversation counts under the CLI. T3's settings name an API-key
    /// sign-in, and still every fact's billing stays unknown: tokens and the
    /// model are kept, no money is stored and none is estimated.
    func testEachCallIsCountedOnceWithTheBillingRouteUnknown() throws {
        let fixture = try home()
        let folder = t3Profile(fixture)
        try conversationFile(folder, Self.conversationA)
        // A second T3 profile whose folder is a link to the first one: a
        // second root that reaches the same file.
        let profile = folder.deletingLastPathComponent().deletingLastPathComponent()
        let linked = t3Profile(fixture, instance: "work").deletingLastPathComponent().deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: profile)
        XCTAssertEqual(AntigravityRoots.roots(home: fixture.home).filter { $0.origin == .t3Code }.count, 2)
        // The CLI's folder: a second copy of the SAME conversation, plus its own.
        let cli = AntigravityRoots.cliConversations(home: fixture.home)
        try conversationFile(cli, Self.conversationA)
        try conversationFile(cli, Self.conversationB)
        // Files the reader must never open sit beside them.
        try Data("token".utf8).write(to: cli.deletingLastPathComponent().appendingPathComponent("oauth_token"))
        try FixtureDatabases.create(cli.appendingPathComponent("conversation_summaries.db"), wal: false, ["CREATE TABLE s (x)"])
        // T3's sign-in setting says "API key": never read, never a route.
        let state = T3AntigravityInstances.stateDirectory(home: fixture.home)
        try Data(#"{"providerInstances":{"antigravity":{"driver":"antigravity","config":{"authMethod":"gemini-api-key"}}}}"#.utf8)
            .write(to: state.appendingPathComponent("settings.json"))

        let ledger = collector(fixture)
        let round = ledger.runRound(now: fixture.now.addingTimeInterval(30))
        XCTAssertNil(round.ledgerFailure)
        XCTAssertTrue(round.committed)
        XCTAssertEqual(round.antigravityUnreadableFiles, 0)
        XCTAssertEqual(round.antigravityUndatedCalls, 0)
        let all = try facts(ledger)
        XCTAssertEqual(all.count, 4, "two calls in A (counted under T3 only) and two in B")
        XCTAssertEqual(all.filter { $0.measurementSource == AntigravityRoots.t3MeasurementSource }.count, 2)
        XCTAssertEqual(all.filter { $0.measurementSource == AntigravityRoots.cliMeasurementSource }.count, 2)
        // The wire pseudonymises session ids: two conversations, two ids.
        XCTAssertEqual(Set(all.map(\.childSessionID)).count, 2)
        for fact in all {
            XCTAssertEqual(fact.billingClass, .unknown, "plan or API: no source records it")
            XCTAssertEqual(fact.provider, AntigravityRoots.providerID)
            XCTAssertEqual(fact.model, "gemini-4-neon-high", "the model still shows")
            XCTAssertEqual(fact.money, [], "agy records no cost; nothing is stored")
            XCTAssertNil(UsagePricingResolution.estimate(provider: fact.provider, billing: fact.billingClass,
                                                         model: fact.model, counts: fact.counts), "never money spent")
            XCTAssertEqual(UsagePricingResolution.gap(provider: fact.provider, billing: fact.billingClass,
                                                      model: fact.model, counts: fact.counts), .routeMissing)
        }
        let neon = try XCTUnwrap(all.first { $0.counts.outputTokens == 260 })
        XCTAssertEqual([neon.counts.inputTokens, neon.counts.cacheReadTokens, neon.counts.outputTokens, neon.counts.reasoningTokens,
                        neon.counts.apiCallCount], [1_000, 4_000, 260, 50, 1])

        // Unchanged files: the next round writes nothing.
        let again = ledger.runRound(now: fixture.now.addingTimeInterval(90))
        XCTAssertFalse(again.committed)
        XCTAssertEqual(try facts(ledger).count, 4)
    }

    func testAGrowingConversationRevisesItsCallsInsteadOfAddingThem() throws {
        let fixture = try home()
        let file = try conversationFile(t3Profile(fixture), Self.conversationA)
        let ledger = collector(fixture)
        XCTAssertTrue(ledger.runRound(now: fixture.now).committed)
        // agy rewrites the call with a larger output and adds a new one.
        let grown = Self.generation(model: "gemini-4-neon", at: Self.at + 60,
                                    usage: Self.usage(input: 10, output: 5, response: "resp-3"))
        let writer = try FixtureDatabases.Writer(file)
        let bigger = Self.step(model: nil, at: nil, usage: Self.usage(input: 1_000, output: 400, cacheRead: 4_000, response: "resp-1"))
        try writer.execute(["INSERT INTO gen_metadata VALUES (1, \(Self.hex(grown)), 1)",
                            "INSERT INTO steps VALUES (3, 15, 3, \(Self.hex(bigger)), NULL, NULL)"])
        writer.close()
        XCTAssertTrue(ledger.runRound(now: fixture.now.addingTimeInterval(120)).committed)
        let all = try facts(ledger)
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(all.map { $0.counts.outputTokens ?? -1 }.sorted(), [5, 100, 400])
        XCTAssertEqual(all.first { $0.counts.outputTokens == 400 }?.sourceRevision, 1)
    }

    func testAnUnreadableConversationIsNamedAndCountsNothing() throws {
        let fixture = try home()
        try conversationFile(t3Profile(fixture), Self.conversationA,
                             rows: ["CREATE TABLE gen_metadata (idx INTEGER, data BLOB)",
                                    "INSERT INTO gen_metadata VALUES (0, X'FF')"])
        let ledger = collector(fixture)
        let round = ledger.runRound(now: fixture.now)
        XCTAssertEqual(round.antigravityUnreadableFiles, 1)
        XCTAssertNil(round.ledgerFailure)
        XCTAssertEqual(try facts(ledger), [])
    }

    // MARK: Hours: each call at its own recorded time

    /// Local accounting time on a fixture day, in whole seconds.
    private static func seconds(_ day: String, _ hour: Int, _ minute: Int) -> Int {
        Int(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970) + hour * 3600 + minute * 60
    }

    private func analytics(_ fixture: UsageFixtureHome) throws -> DesktopUsageAnalytics {
        let data = try Data(contentsOf: fixture.dataDirectory.appendingPathComponent(UsageHistoryDocument.fileName))
        return try DesktopUsageAnalytics(data: data)
    }

    /// Tokens per hour key of one day's hourly view, Antigravity only.
    private func hours(_ history: DesktopUsageAnalytics, _ range: DesktopUsageAnalytics.Range, now: Date)
        -> (byHour: [String: Double], unplaced: Double, total: Double, tools: [String], reason: String?) {
        let view = history.present(.init(range: range, metric: .tokens, dimension: .tool, tool: "antigravity"), now: now)
        var byHour: [String: Double] = [:]
        for stack in view.stacks where stack.total > 0 { byHour[stack.bucket.key] = stack.total }
        return (byHour, view.hourly?.unplaced.total ?? -1, view.rangeTotal, view.hourly?.tools ?? [],
                view.hourly?.chartUnavailable)
    }

    /// Real ingestion, then the history document the collector publishes and
    /// the Today/Yesterday view built from it: every Antigravity call (T3 and
    /// CLI) sits in the hour it was recorded at, Yesterday included, and
    /// nothing is left "not by the hour". A call with no recorded time, in a
    /// file whose other calls are dated, is left out: it never borrows
    /// another call's hour (or day).
    func testTodayAndYesterdayPlaceEachCallInItsOwnHour() throws {
        let fixture = try home() // 2026-11-14 12:00
        let today = "2026-11-14", yesterday = "2026-11-13"
        try conversationFile(t3Profile(fixture), Self.conversationA, rows: Self.generationRows([
            Self.generation(model: "gemini-4-neon", at: Self.seconds(today, 9, 10),
                            usage: Self.usage(input: 1_000, output: 100, response: "t3-0910")),
            Self.generation(model: "gemini-4-neon", at: Self.seconds(today, 11, 40),
                            usage: Self.usage(input: 2_000, output: 200, response: "t3-1140")),
            Self.generation(model: "gemini-4-neon", at: Self.seconds(yesterday, 22, 30),
                            usage: Self.usage(input: 4_000, output: 400, response: "t3-2230")),
            // Recorded with no time at all.
            Self.generation(model: "gemini-4-neon", at: nil,
                            usage: Self.usage(input: 8_000, output: 800, response: "t3-undated")),
        ], id: Self.conversationA))
        try conversationFile(AntigravityRoots.cliConversations(home: fixture.home), Self.conversationB,
                             rows: Self.generationRows([
                                 Self.generation(model: "gemini-4-neon", at: Self.seconds(today, 9, 50),
                                                 usage: Self.usage(input: 16_000, output: 1_600, response: "cli-0950")),
                             ], id: Self.conversationB))

        let now = fixture.now.addingTimeInterval(30)
        let round = collector(fixture).runRound(now: now)
        XCTAssertNil(round.ledgerFailure)
        XCTAssertNil(round.historyFailure)
        XCTAssertEqual(round.antigravityUndatedCalls, 1)

        let history = try analytics(fixture)
        let shownToday = hours(history, .today, now: now)
        XCTAssertNil(shownToday.reason, "hourly bars are drawn")
        XCTAssertTrue(shownToday.tools.contains("Antigravity"), "\(shownToday.tools)")
        XCTAssertEqual(shownToday.byHour, ["\(today)T09": 1_100 + 17_600, "\(today)T11": 2_200])
        XCTAssertEqual(shownToday.unplaced, 0, "no Antigravity usage is left without an hour")
        XCTAssertEqual(shownToday.total, 1_100 + 17_600 + 2_200, "the undated call is in no day either")

        let shownYesterday = hours(history, .yesterday, now: now)
        XCTAssertEqual(shownYesterday.byHour, ["\(yesterday)T22": 4_400])
        XCTAssertEqual(shownYesterday.unplaced, 0)
        XCTAssertEqual(shownYesterday.total, 4_400)
    }

    /// The hour comes from the ledger query itself: each Antigravity source
    /// groups by its own call time, like OpenCode, and a day source does not.
    func testTheHourExpressionCoversEveryOneCallSource() {
        for source in UsageHistoryHours.factSources {
            XCTAssertTrue(UsageLedgerGrouping.hour.sqlExpression.contains("'\(source)'"), source)
        }
        XCTAssertEqual(UsageHistoryHours.factSources,
                       [OpenCodeLedgerMeasurementSource.messageUsage] + AntigravityRoots.measurementSources)
        XCTAssertFalse(UsageLedgerGrouping.hour.sqlExpression.contains(CLILedgerMeasurementSource.claudeCode))
    }

    // MARK: Read paths

    func testAntigravityUsageIsReadByReportsHistoryAndQueries() {
        for source in AntigravityRoots.measurementSources {
            XCTAssertTrue(UsageLedgerMeasurementSources.supported.contains(source), source)
            XCTAssertTrue(UsageHistoryPublication.sources.contains(source), source)
            XCTAssertTrue(UsageHistoryHours.measurementSources.contains(source), source)
        }
        XCTAssertEqual(UsageHistoryLabels.tool(UsageHarness.antigravity.rawValue).label, "Antigravity")
    }

    private func appSource(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/" + relative), encoding: .utf8)
    }

    /// Mac-only files, checked as source here: the Mac's ledger round runs
    /// the same Core lane with this Mac's home, and every Mac read of the
    /// ledger (reports, history, the agent CLI, budgets) takes this one list.
    func testTheMacLedgerRoundRunsTheAntigravityLane() throws {
        let round = try appSource("Services/CLILedgerIngestionService.swift")
        XCTAssertTrue(round.contains("AntigravityLedgerIngestion.run(home: registry.homeURL, store: store,"))
        let reports = try appSource("Services/UsageReportCoordinator.swift")
        XCTAssertTrue(reports.contains("+ AntigravityRoots.measurementSources"))
    }
}
