@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
@testable import VisualizerCollectorKit
import XCTest

/// Issue #5: Google Gemini prices and routes, Antigravity conversations (T3
/// Code and the CLI) into the ledger, and T3's Antigravity lifecycle. Every
/// database here is a synthetic fixture with hand-encoded protobuf; no real
/// tool file is opened.
final class LinuxGemini5Tests: XCTestCase {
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

    static func usage(input: Int, output: Int, cacheRead: Int = 0, cacheWrite: Int = 0, thinking: Int = 0,
                      response: String? = nil) -> [UInt8] {
        PB.int(2, input) + PB.int(3, output) + PB.int(4, cacheWrite) + PB.int(5, cacheRead) + PB.int(9, thinking)
            + (response.map { PB.text(11, $0) } ?? [])
    }

    static func timestamp(_ seconds: Int) -> [UInt8] { PB.int(1, seconds) + PB.int(2, 250_000_000) }

    static func generation(model: String?, at seconds: Int?, usage: [UInt8], retries: [[UInt8]] = []) -> [UInt8] {
        var data = PB.bytes(4, usage)
        if let seconds { data += PB.bytes(9, PB.bytes(4, timestamp(seconds))) }
        if let model { data += PB.text(19, model) }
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

    /// The table layout a real conversation database has (issue #5 design
    /// check): more tables and columns than the reader selects.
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
    static let at = Int(UsageFixtureHome.defaultNow.timeIntervalSince1970) - 600

    /// One conversation: a Neon call with a retry, a step repeating that call
    /// with a larger output, and a step without a response id.
    static func conversationRows(id: String, at: Int = LinuxGemini5Tests.at) -> [String] {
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

    private func conversationFile(_ folder: URL, _ id: String, wal: Bool = true, rows: [String]? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(id + ".db")
        try FixtureDatabases.create(file, wal: wal, rows ?? Self.conversationRows(id: id))
        return file
    }

    private func t3Profile(_ fixture: UsageFixtureHome, instance: String = "antigravity") -> URL {
        AntigravityRoots.t3StateDirectory(home: fixture.home)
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

    // MARK: Prices and routes

    private func counts(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, calls: Int64? = 1) -> UsageLedgerCounts {
        UsageLedgerCounts(totalTokens: input + output + cacheRead, inputTokens: input, cacheReadTokens: cacheRead,
                          cacheWriteTokens: 0, outputTokens: output, apiCallCount: calls)
    }

    private func amount(_ provider: String, _ billing: BillingClass, _ model: String,
                        _ counts: UsageLedgerCounts) -> Int64? {
        UsagePricingResolution.estimate(provider: provider, billing: billing, model: model, counts: counts)?.amount.value
    }

    func testGooglePricesAreExactIdsFromTheOfficialList() {
        let million = counts(input: 1_000_000, output: 1_000_000)
        // Gemini 4 Neon: $3 in + $15 out; cached input $0.15.
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-4-neon", million), 18_000_000)
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-4-neon", counts(input: 0, output: 1, cacheRead: 1_000_000)), 150_015)
        XCTAssertEqual(amount("google", .meteredAPI, "google/gemini-4-neon", million), 18_000_000, "a namespace is harmless")
        XCTAssertEqual(amount("gemini", .meteredAPI, "models/gemini-4-carbon", million), 24_000_000)
        XCTAssertEqual(amount("google-ai-studio", .meteredAPI, "gemini-4-hydrogen", million), 9_000_000)
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-2.5-flash-lite", million), 500_000)
        // Enumerated effort variants share the base price; other suffixes do not.
        for variant in ["gemini-4-neon-high", "gemini-4-neon-extra-low", "gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-tiered"] {
            XCTAssertEqual(amount("google", .meteredAPI, variant, million), 18_000_000, variant)
        }
        for unpriced in ["gemini-4-neon-preview-x", "gemini-4-neon-2", "gemini-4", "gemini-4-neo", "gemini-pro-orchestrator-neon",
                         "gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.8-flash-low", "xgemini-4-neon"] {
            XCTAssertNil(amount("google", .meteredAPI, unpriced, million), unpriced)
            XCTAssertEqual(UsagePricingResolution.gap(provider: "google", billing: .meteredAPI, model: unpriced, counts: million),
                           .rateMissing, unpriced)
        }
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.8-flash"), "List price changes on 2027-01-01")
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.6-flash-high"), "List price changes on 2027-01-01")
        XCTAssertNotNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-pro-orchestrator-neon"))
        XCTAssertNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-4-neon"))
        // 3.1 Pro: a single request over 200K prompt tokens is the long tier
        // ($4 in instead of $2), for the whole request.
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-3.1-pro-preview", counts(input: 100_000, output: 1)), 200_012)
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-3.1-pro-preview", counts(input: 300_000, output: 1)), 1_200_018)
        XCTAssertEqual(PricingProvenance.currentEntry(provider: "google", model: "gemini-4-neon")?.sourceURL,
                       "https://ai.google.dev/gemini-api/docs/pricing")
        XCTAssertEqual(PricingProvenance.currentEntry(provider: "google", model: "gemini-4-neon")?.verifiedDate, "2026-12-10")
    }

    func testRoutesNeverBorrowAGooglePrice() {
        let million = counts(input: 1_000_000, output: 1_000_000)
        // Gateways keep their own amounts (lane nil); Vertex has no verified list.
        for provider in ["nous", "openrouter", "vertex", "vertex-ai", "google-vertex"] {
            XCTAssertNil(amount(provider, .meteredAPI, "google/gemini-4-neon", million), provider)
        }
        XCTAssertEqual(UsageBillingRouteRules.route(provider: "vertex", baseURL: nil).providerID, "google-vertex")
        let host = UsageBillingRouteRules.route(provider: "custom", baseURL: "https://generativelanguage.googleapis.com/v1beta")
        XCTAssertEqual([host.billingClass.rawValue, host.providerID, host.pricingLane],
                       [BillingClass.meteredAPI.rawValue, "google-ai-studio", "google"])
        let vertexHost = UsageBillingRouteRules.route(provider: "custom", baseURL: "https://europe-west4-aiplatform.googleapis.com/v1")
        XCTAssertEqual(vertexHost.providerID, "google-vertex")
        XCTAssertNil(vertexHost.pricingLane)

        // Antigravity's plan route: only an API equivalent, priced by MODEL
        // family (it also serves Claude), never from the route alone.
        let plan = UsageBillingRouteRules.antigravityPlanProviderID
        XCTAssertEqual(UsagePricingResolution.estimate(provider: plan, billing: .subscriptionIncluded, model: "gemini-4-neon-high",
                                                       counts: million)?.kind, .subscriptionAPIEquivalent)
        XCTAssertEqual(amount(plan, .subscriptionIncluded, "gemini-4-neon-high", million), 18_000_000)
        XCTAssertNotNil(amount(plan, .subscriptionIncluded, "claude-opus-5-5", million))
        XCTAssertNil(amount(plan, .subscriptionIncluded, "gemini-pro-orchestrator-neon", million))
        XCTAssertNil(amount(plan, .subscriptionIncluded, "mystery-model", million))
        XCTAssertNil(amount(plan, .meteredAPI, "gemini-4-neon", million), "the plan id never proves a metered price")
        XCTAssertEqual(UsageBillingRouteRules.route(provider: plan, baseURL: nil).billingClass, .unknown,
                       "a bare plan id proves no billing class")
        XCTAssertNil(amount(AntigravityRoots.unknownRouteProviderID, .unknown, "gemini-4-neon", million))
        XCTAssertEqual(UsagePricingResolution.gap(provider: AntigravityRoots.unknownRouteProviderID, billing: .unknown,
                                                  model: "gemini-4-neon", counts: million), .routeMissing)
    }

    func testCollectorStrictPricingKeepsEveryGoogleRow() {
        let mac = PricingProvenance.current.rows.filter { $0.provider == "google" }
        let linux = CollectorUsageLedger.strictPricing.rows.filter { $0.provider == "google" }
        XCTAssertEqual(mac.count, 9)
        XCTAssertEqual(linux.map(\.entryID), mac.map(\.entryID), "Google has no catch-all row to strip")
        XCTAssertFalse(mac.contains { $0.entryID == PricingProvenance.fallbackEntryID(provider: "google") })
    }

    func testGeminiDisplayNames() {
        XCTAssertEqual(ModelDisplayName.shortName(for: "google/gemini-4-neon-high"), "Gemini 4 Neon High")
        XCTAssertEqual(ModelDisplayName.shortName(for: "gemini-3.1-pro-preview"), "Gemini 3.1 Pro Preview")
        XCTAssertEqual(UsageHistoryLabels.tool(UsageHarness.antigravity.rawValue).label, "Antigravity")
        XCTAssertTrue(UsageHistoryHours.harnesses.contains(.antigravity))
        XCTAssertTrue(UsageHistoryHours.factSources.contains(AntigravityRoots.t3MeasurementSource))
    }

    // MARK: Reader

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

    // MARK: Sign-in

    func testT3SignInComesOnlyFromItsSettingsKeys() throws {
        let fixture = try home()
        let settings = fixture.root.appendingPathComponent("settings.json")
        func signIns(_ json: String?) throws -> [String: AntigravitySignIn] {
            if let json { try Data(json.utf8).write(to: settings) }
            return AntigravityRoots.t3Instances(settingsURL: settings)
        }
        // No settings file: T3's default instance with T3's explicit default.
        XCTAssertEqual(try signIns(nil), ["antigravity": .googleAccount])
        // The real shape: the instance has no authMethod key.
        XCTAssertEqual(try signIns(#"{"providerInstances":{"antigravity":{"driver":"antigravity","enabled":true,"config":{"binaryPath":"agy"}}}}"#),
                       ["antigravity": .googleAccount])
        XCTAssertEqual(try signIns(#"{"providerInstances":{"antigravity":{"driver":"antigravity"}}}"#), ["antigravity": .googleAccount])
        XCTAssertEqual(try signIns(#"""
            {"providerInstances":{"work":{"driver":"antigravity","config":{"authMethod":"gemini-api-key"}},
             "team":{"driver":"antigravity","config":{"authMethod":"oauth-business"}},
             "cloud":{"driver":"antigravity","config":{"authMethod":"agent-platform"}},
             "odd":{"driver":"antigravity","config":{"authMethod":"something-new"}},
             "typed":{"driver":"antigravity","config":{"authMethod":5}},
             "other":{"driver":"codex","config":{"authMethod":"oauth-personal"}}}}
            """#), ["antigravity": .googleAccount, "work": .geminiAPIKey, "team": .geminiEnterprise,
                    "cloud": .agentPlatform, "odd": .unknown, "typed": .unknown])
        XCTAssertEqual(try signIns(#"{"providerInstances":{"antigravity":{"driver":"codex"}}}"#), [:])
        XCTAssertEqual(try signIns("not json"), [:], "an unreadable file proves nothing")
        XCTAssertEqual(AntigravitySignIn.googleAccount.route.billingClass, .subscriptionIncluded)
        XCTAssertEqual(AntigravitySignIn.geminiAPIKey.route.providerID, "google-ai-studio")
        XCTAssertEqual(AntigravitySignIn.agentPlatform.route.providerID, "google-vertex")
        XCTAssertEqual(AntigravitySignIn.unknown.route.billingClass, .unknown)
    }

    // MARK: Collector → wire → Mac

    private func collector(_ fixture: UsageFixtureHome) -> CollectorUsageLedger {
        CollectorUsageLedger(.init(dataDirectory: fixture.dataDirectory, environment: fixture.environment,
                                   homeURL: fixture.home, machineID: CollectorUsageLedgerTests.machineID,
                                   proposedInstallationID: CollectorUsageLedgerTests.installationID))
    }

    func testCollectorPublishesEachCallOnceForTheMac() throws {
        // Real clock: T3's sign-in proves a call's route only for calls made
        // after its settings last changed (PR #8 review 1, finding 1), and
        // the folders below are made now.
        let fixture = try home(now: Date())
        let folder = t3Profile(fixture)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let at = Int(Date().timeIntervalSince1970) + 1
        // T3's default instance profile, and the CLI's own folder holding a
        // second copy of the SAME conversation plus one of its own.
        _ = try conversationFile(folder, Self.conversationA, rows: Self.conversationRows(id: Self.conversationA, at: at))
        let cli = AntigravityRoots.cliConversations(home: fixture.home)
        _ = try conversationFile(cli, Self.conversationA, rows: Self.conversationRows(id: Self.conversationA, at: at))
        _ = try conversationFile(cli, Self.conversationB, rows: Self.conversationRows(id: Self.conversationB, at: at))
        // Files the reader must never open sit beside them.
        try Data("token".utf8).write(to: cli.deletingLastPathComponent().appendingPathComponent("oauth_token"))
        try FixtureDatabases.create(cli.appendingPathComponent("conversation_summaries.db"), wal: false, ["CREATE TABLE s (x)"])

        let ledger = collector(fixture)
        let round = ledger.runRound(now: fixture.now.addingTimeInterval(30))
        XCTAssertNil(round.ledgerFailure)
        XCTAssertTrue(round.committed)
        XCTAssertEqual(round.antigravityUnreadableFiles, 0)
        let facts = try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL)).facts
            .filter { $0.harness == .antigravity }
        XCTAssertEqual(facts.count, 4, "two calls in A (counted under T3 only) and two in B")

        let t3 = facts.filter { $0.measurementSource == AntigravityRoots.t3MeasurementSource }
        XCTAssertEqual(t3.count, 2)
        for fact in t3 {
            XCTAssertEqual(fact.provider, UsageBillingRouteRules.antigravityPlanProviderID)
            XCTAssertEqual(fact.billingClass, .subscriptionIncluded)
            XCTAssertEqual(fact.model, "gemini-4-neon-high")
            XCTAssertEqual(fact.money, [], "agy records no cost; nothing is stored")
        }
        let neon = try XCTUnwrap(t3.first { $0.counts.outputTokens == 260 })
        // On the Mac the read-time price list gives the plan's API equivalent:
        // 1,000 x $3 + 4,000 x $0.15 + 260 x $15 per million.
        XCTAssertEqual(UsagePricingResolution.apiEquivalent(provider: neon.provider, billing: neon.billingClass,
                                                            model: neon.model, counts: neon.counts)?.amount.amount.value,
                       3_000 + 600 + 3_900)

        let standalone = facts.filter { $0.measurementSource == AntigravityRoots.cliMeasurementSource }
        XCTAssertEqual(standalone.count, 2)
        for fact in standalone {
            XCTAssertEqual(fact.provider, AntigravityRoots.unknownRouteProviderID)
            XCTAssertEqual(fact.billingClass, .unknown, "no file proves the standalone CLI's sign-in")
            XCTAssertNil(UsagePricingResolution.apiEquivalent(provider: fact.provider, billing: fact.billingClass,
                                                              model: fact.model, counts: fact.counts))
        }
        XCTAssertEqual(Set(facts.map(\.childSessionID)).count, 2)

        // Unchanged files: the next round writes nothing.
        let again = ledger.runRound(now: fixture.now.addingTimeInterval(90))
        XCTAssertFalse(again.committed)
        XCTAssertEqual(try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL)).facts
            .filter { $0.harness == .antigravity }.count, 4)
    }

    func testAGrowingConversationRevisesItsCallsInsteadOfAddingThem() throws {
        let fixture = try home()
        let folder = t3Profile(fixture)
        let file = try conversationFile(folder, Self.conversationA)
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
        let facts = try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL)).facts
            .filter { $0.harness == .antigravity }
        XCTAssertEqual(facts.count, 3)
        XCTAssertEqual(facts.map { $0.counts.outputTokens ?? -1 }.sorted(), [5, 100, 400])
        XCTAssertEqual(facts.first { $0.counts.outputTokens == 400 }?.sourceRevision, 1)
    }

    func testUnreadableConversationIsNamedAndRetried() throws {
        let fixture = try home()
        _ = try conversationFile(t3Profile(fixture), Self.conversationA,
                                 rows: ["CREATE TABLE gen_metadata (idx INTEGER, data BLOB)",
                                        "INSERT INTO gen_metadata VALUES (0, X'FF')"])
        let round = collector(fixture).runRound(now: fixture.now)
        XCTAssertEqual(round.antigravityUnreadableFiles, 1)
        XCTAssertNil(round.ledgerFailure)
    }

    // MARK: T3 lifecycle

    static let t3Schema = [
        "CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT, deleted_at TEXT)",
        "CREATE TABLE orchestration_v2_projection_messages (message_id TEXT PRIMARY KEY, thread_id TEXT, body TEXT)",
        """
        CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
            ordinal INTEGER NOT NULL, provider TEXT NOT NULL, provider_thread_id TEXT, status TEXT NOT NULL,
            requested_at TEXT NOT NULL, completed_at TEXT, payload_json TEXT NOT NULL)
        """,
        "CREATE UNIQUE INDEX orchestration_v2_projection_runs_thread_ordinal_idx ON orchestration_v2_projection_runs(thread_id, ordinal)",
        "CREATE INDEX orchestration_v2_projection_runs_provider_thread_idx ON orchestration_v2_projection_runs(provider_thread_id)",
        "CREATE INDEX orchestration_v2_projection_runs_thread_status_idx ON orchestration_v2_projection_runs(thread_id, status)",
        """
        CREATE TABLE orchestration_v2_projection_provider_sessions (provider_session_id TEXT PRIMARY KEY, thread_id TEXT,
            provider TEXT NOT NULL, status TEXT NOT NULL, model TEXT, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL,
            driver TEXT, provider_instance_id TEXT)
        """,
        "CREATE INDEX orchestration_v2_projection_provider_sessions_thread_idx ON orchestration_v2_projection_provider_sessions(thread_id)",
        "CREATE INDEX orchestration_v2_projection_provider_sessions_instance_status_idx ON orchestration_v2_projection_provider_sessions(provider_instance_id, status)",
        """
        CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, thread_id TEXT,
            owner_node_id TEXT, provider TEXT NOT NULL, provider_session_id TEXT, status TEXT NOT NULL,
            first_run_ordinal INTEGER, last_run_ordinal INTEGER, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL,
            driver TEXT, provider_instance_id TEXT)
        """,
        "CREATE INDEX orchestration_v2_projection_provider_threads_thread_idx ON orchestration_v2_projection_provider_threads(thread_id)",
        "CREATE INDEX orchestration_v2_projection_provider_threads_session_idx ON orchestration_v2_projection_provider_threads(provider_session_id)",
        "CREATE INDEX orchestration_v2_projection_provider_threads_owner_idx ON orchestration_v2_projection_provider_threads(owner_node_id)",
        "CREATE INDEX orchestration_v2_projection_provider_threads_instance_status_idx ON orchestration_v2_projection_provider_threads(provider_instance_id, status)",
        """
        CREATE TABLE orchestration_v2_projection_runtime_requests (runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
            node_id TEXT NOT NULL, provider_turn_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL,
            resolved_at TEXT, payload_json TEXT NOT NULL)
        """,
        "CREATE INDEX orchestration_v2_projection_runtime_requests_thread_status_idx ON orchestration_v2_projection_runtime_requests(thread_id, status)",
    ]

    static func native(_ n: Int) -> String { String(format: "dddddddd-0000-4000-8000-%012d", n) }

    static func providerThread(_ n: Int, status: String = "active", driver: String = "antigravity",
                               instance: String = "antigravity", owner: String? = nil, strength: String = "strong") -> String {
        """
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('pt\(n)', 't\(n)', \(FixtureDatabases.text(owner)),
            '\(driver)', 'ps\(n)', '\(status)', 1, 2, '2026-11-14T10:00:00Z',
            '{"nativeThreadRef":{"driver":"\(driver)","nativeId":"\(native(n).uppercased())","strength":"\(strength)"}}',
            '\(driver)', '\(instance)')
        """
    }

    static func run(_ n: Int, ordinal: Int, status: String, model: String = "gemini-4-neon") -> String {
        """
        INSERT INTO orchestration_v2_projection_runs VALUES ('r\(n)-\(ordinal)', 't\(n)', \(ordinal), 'antigravity', 'pt\(n)',
            '\(status)', '2026-11-14T10:0\(ordinal):00Z', NULL, '{"modelSelection":{"model":"\(model)"}}')
        """
    }

    static func session(_ n: Int, status: String = "running") -> String {
        """
        INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('ps\(n)', 't\(n)', 'antigravity', '\(status)',
            'gemini-4-carbon', '2026-11-14T10:00:00Z', '{}', 'antigravity', 'antigravity')
        """
    }

    private func statev2(_ fixture: UsageFixtureHome, _ rows: [String]) throws -> URL {
        let folder = AntigravityRoots.t3StateDirectory(home: fixture.home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("statev2.sqlite")
        try FixtureDatabases.create(file, wal: true, Self.t3Schema + rows)
        return file
    }

    func testLifecycleQueryIsIndexBacked() throws {
        let fixture = try home()
        let file = try statev2(fixture, (1...40).flatMap { n in
            [Self.providerThread(n, instance: n % 2 == 0 ? "antigravity" : "other"), Self.run(n, ordinal: 1, status: "completed"),
             Self.run(n, ordinal: 2, status: "running"), Self.session(n)]
        } + ["ANALYZE"])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + T3AntigravityLifecycle.query, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, "[\"antigravity\"]", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { plan.append(String(cString: sqlite3_column_text(statement, 3))) }
        let text = plan.joined(separator: "\n")
        XCTAssertTrue(text.contains("SEARCH p USING INDEX orchestration_v2_projection_provider_threads_instance_status_idx"), text)
        XCTAssertTrue(text.contains("orchestration_v2_projection_runs_thread_ordinal_idx"), text)
        XCTAssertTrue(text.contains("orchestration_v2_projection_runtime_requests_thread_status_idx"), text)
        XCTAssertTrue(text.contains("SEARCH s USING INDEX sqlite_autoindex_orchestration_v2_projection_provider_sessions_1"), text)
        for line in plan where line.contains("SCAN") {
            XCTAssertTrue(line.contains("json_each"), "only the bound id list is scanned: \(line)")
        }
        XCTAssertFalse(text.contains("messages"), text)
    }

    func testLifecycleStatesFromStatev2WithoutTouchingTheFolder() throws {
        let fixture = try home()
        let file = try statev2(fixture, [
            Self.providerThread(1), Self.run(1, ordinal: 1, status: "completed"), Self.run(1, ordinal: 2, status: "running"), Self.session(1),
            Self.providerThread(2), Self.run(2, ordinal: 1, status: "running"), Self.session(2),
            "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('q', 't2', 'n', NULL, 'approval', 'pending', 'x', NULL, '{}')",
            Self.providerThread(3, status: "idle"), Self.run(3, ordinal: 1, status: "completed"), Self.session(3, status: "ready"),
            Self.providerThread(4), Self.run(4, ordinal: 1, status: "failed"), Self.session(4),
            Self.providerThread(5, status: "idle"), Self.run(5, ordinal: 1, status: "completed"), Self.session(5, status: "stopped"),
            Self.providerThread(6, status: "idle"), Self.session(6, status: "ready"),
            // Never read: another driver, a remote owner, a weak reference,
            // another instance, a closed thread.
            Self.providerThread(7, driver: "codex"), Self.providerThread(8, owner: "node-b"),
            Self.providerThread(9, strength: "weak"), Self.providerThread(10, instance: "other"),
            Self.providerThread(11, status: "closed"),
        ])
        let folder = file.deletingLastPathComponent()
        let before = FixtureDatabases.folderStamps(folder)
        let threads = try XCTUnwrap(T3AntigravityLifecycle.threads(databaseURL: file, instanceIDs: ["antigravity"]))
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), before)
        XCTAssertEqual(Set(threads.keys), Set((1...6).map(Self.native)))
        XCTAssertEqual((1...6).map { threads[Self.native($0)]?.state },
                       [.working, .waiting, .finished, .failed, .ended, .idle])
        XCTAssertEqual(threads[Self.native(1)]?.model, "gemini-4-neon", "the latest run's model")
        XCTAssertEqual(threads[Self.native(6)]?.model, "gemini-4-carbon", "no run yet: the session's model")

        // With a live writer (WAL and shared memory present) the same answer.
        let writer = try FixtureDatabases.Writer(file)
        defer { writer.close() }
        try writer.execute(["INSERT INTO orchestration_v2_projection_threads VALUES ('t1', 'x', NULL)"])
        let live = FixtureDatabases.folderStamps(folder)
        XCTAssertEqual(T3AntigravityLifecycle.threads(databaseURL: file, instanceIDs: ["antigravity"])?.count, 6)
        XCTAssertEqual(Set(FixtureDatabases.folderStamps(folder).keys), Set(live.keys))

        XCTAssertEqual(T3AntigravityLifecycle.threads(databaseURL: folder.appendingPathComponent("absent.sqlite"),
                                                      instanceIDs: ["antigravity"]), [:])
    }

    // MARK: T3 lifecycle → live rows (design check 2: in this PR)

    private static let t3Now = ISO8601DateFormatter().date(from: "2026-11-14T10:30:00Z")!
    private static let collectorProcess = CollectorProcess(pid: 100, executablePath: "/usr/local/bin/visualizer-collector")
    private static let agyProcess = CollectorProcess(pid: 200, executablePath: "/opt/fixture/bin/agy")

    private func lifecycleFixture(_ extra: [String] = []) throws -> UsageFixtureHome {
        let fixture = try home()
        _ = try statev2(fixture, [
            Self.providerThread(1), Self.run(1, ordinal: 1, status: "completed"), Self.run(1, ordinal: 2, status: "running"), Self.session(1),
            Self.providerThread(2), Self.run(2, ordinal: 1, status: "running"), Self.session(2),
            "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('q', 't2', 'n', NULL, 'approval', 'pending', 'x', NULL, '{}')",
            Self.providerThread(3, status: "idle"), Self.run(3, ordinal: 1, status: "completed"), Self.session(3, status: "ready"),
            Self.providerThread(4), Self.run(4, ordinal: 1, status: "failed"), Self.session(4),
            Self.providerThread(5, status: "idle"), Self.run(5, ordinal: 1, status: "completed"), Self.session(5, status: "stopped"),
            Self.providerThread(6, status: "idle"), Self.session(6, status: "ready"),
            Self.providerThread(7, driver: "codex"),
        ] + extra)
        return fixture
    }

    func testT3AntigravityThreadsBecomeLiveRowsWithEveryUnreportedValueUnknown() throws {
        let fixture = try lifecycleFixture([
            "INSERT INTO orchestration_v2_projection_threads VALUES ('t1', 'Fixture thread title', NULL)",
            "INSERT INTO orchestration_v2_projection_threads VALUES ('t3', 'Deleted title', '2026-11-14T10:05:00Z')",
            "INSERT INTO orchestration_v2_projection_threads VALUES ('t4', 'bad' || char(10) || 'title', NULL)",
        ])
        let collector = AntigravityCollector.standard(home: fixture.home)
        XCTAssertEqual(collector.provider, "antigravity")
        let reading = try collector.collect(processes: FixedProcessTable([Self.collectorProcess, Self.agyProcess]), now: Self.t3Now)
        let rows = Dictionary(uniqueKeysWithValues: reading.sessions.map { ($0.id, $0) })
        XCTAssertEqual(Set(rows.keys), Set((1...6).map(Self.native)), "only the Antigravity driver's threads, by agy conversation id")
        XCTAssertEqual((1...6).map { rows[Self.native($0)]?.status },
                       ["working", "available", "available", "available", "dead", "available"])
        XCTAssertEqual((1...6).map { rows[Self.native($0)]?.operationalState },
                       ["working", "free", "free", "free", "dead", "free"])
        let first = try XCTUnwrap(rows[Self.native(1)])
        XCTAssertEqual(first.provider, "antigravity", "the tool, never Google and never T3")
        XCTAssertEqual(first.role, "session")
        XCTAssertEqual(first.model, "gemini-4-neon")
        XCTAssertEqual(first.displayName, "Fixture thread title")
        XCTAssertEqual(first.displayNameSource, "t3")
        XCTAssertEqual(first.timestamps?.currentTaskStartedAt, ISO8601DateFormatter().date(from: "2026-11-14T10:02:00Z"))
        XCTAssertEqual(rows[Self.native(6)]?.model, "gemini-4-carbon")
        XCTAssertNil(rows[Self.native(3)]?.displayName, "a deleted thread's title is not used")
        XCTAssertNil(rows[Self.native(4)]?.displayName, "a title with a control character is not used")
        XCTAssertNotNil(rows[Self.native(5)]?.timestamps?.endedAt)
        for row in reading.sessions {
            XCTAssertNil(row.backendProvider, "no source reports the backend here")
            XCTAssertNil(row.contextUsed); XCTAssertNil(row.contextLimit); XCTAssertNil(row.contextFraction)
            XCTAssertNil(row.tokens, "statev2 is never a usage source")
            XCTAssertNil(row.costs)
            XCTAssertTrue(row.children.isEmpty)
        }
        XCTAssertNil(reading.rateLimits, "no limits source")
    }

    func testWithoutAnAgyProcessNothingIsPublishedAsWorking() throws {
        let fixture = try lifecycleFixture()
        let collector = AntigravityCollector.standard(home: fixture.home)
        let read = try collector.collect(processes: FixedProcessTable([Self.collectorProcess]), now: Self.t3Now)
        XCTAssertEqual(read.sessions.first { $0.id == Self.native(1) }?.status, "unknown")
        XCTAssertEqual(read.sessions.first { $0.id == Self.native(1) }?.operationalState, "unknown")
        // An unread process table proves nothing: T3's own state stands.
        let unread = try collector.collect(processes: FixedProcessTable([]), now: Self.t3Now)
        XCTAssertEqual(unread.sessions.first { $0.id == Self.native(1) }?.status, "working")
    }

    func testOldThreadsAbsentT3AndForeignInstancesPublishNothing() throws {
        let fixture = try lifecycleFixture()
        let collector = AntigravityCollector.standard(home: fixture.home)
        let later = Self.t3Now.addingTimeInterval(AntigravityCollector.rosterRecencyWindow + 3_600)
        XCTAssertEqual(try collector.collect(processes: FixedProcessTable([Self.collectorProcess, Self.agyProcess]), now: later).sessions, [])

        let empty = try home()
        XCTAssertEqual(try AntigravityCollector.standard(home: empty.home)
            .collect(processes: FixedProcessTable([Self.collectorProcess]), now: Self.t3Now).sessions, [])

        // Settings that name no Antigravity instance (T3's default one
        // removed) read no threads.
        let settings = AntigravityRoots.t3StateDirectory(home: fixture.home).appendingPathComponent("settings.json")
        try Data(#"{"providerInstances":{"antigravity":{"driver":"codex"}}}"#.utf8).write(to: settings)
        XCTAssertEqual(try collector.collect(processes: FixedProcessTable([Self.collectorProcess, Self.agyProcess]), now: Self.t3Now).sessions, [])
    }

    func testTheStandardReadersIncludeAntigravity() {
        let readers = CollectorReaders.standard(environment: ["HOME": "/nonexistent-fixture-home"], machineID: "fixture")
        XCTAssertEqual(readers.map(\.provider), ["claude", "codex", "hermes", "opencode", "antigravity"])
        XCTAssertEqual(CollectorReaders.providers.last, SessionProvider.antigravity.rawValue)
    }
}
