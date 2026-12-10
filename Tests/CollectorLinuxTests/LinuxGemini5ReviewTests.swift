@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// PR #8 review 1 (issue #5), one test group per blocking finding. Every
/// database is a synthetic fixture with hand-encoded protobuf; no real tool
/// file is opened. The first test of each group uses only API the reviewed
/// head already had, so it runs there and fails.
final class LinuxGemini5ReviewTests: XCTestCase {
    private typealias PB = LinuxGemini5Tests.PB
    private var fixtures: [UsageFixtureHome] = []

    override func tearDown() {
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    private func home(now: Date = Date()) throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome(now: now)
        fixtures.append(fixture)
        return fixture
    }

    // MARK: Fixtures

    static let conversation = "eeeeeeee-0000-4000-8000-00000000000e"

    /// A usage block; `modelID` is the call's own model id (field 1).
    static func usage(modelID: Int? = nil, input: Int, output: Int, response: String) -> [UInt8] {
        (modelID.map { PB.int(1, $0) } ?? []) + PB.int(2, input) + PB.int(3, output) + PB.text(11, response)
    }

    /// A generation row: its own name (19) and model id (3), its usage, its
    /// time and its retries.
    static func generation(name: String?, modelID: Int?, at seconds: Int, usage: [UInt8],
                           retries: [[UInt8]] = []) -> [UInt8] {
        var data = PB.bytes(4, usage) + PB.bytes(9, PB.bytes(4, LinuxGemini5Tests.timestamp(seconds)))
        if let name { data += PB.text(19, name) }
        if let modelID { data += PB.int(3, modelID) }
        for retry in retries { data += PB.bytes(17, PB.bytes(2, retry)) }
        return PB.bytes(1, data)
    }

    static func rows(_ generations: [[UInt8]], id: String = conversation) -> [String] {
        LinuxGemini5Tests.realLayout + ["INSERT INTO trajectory_meta VALUES ('\(id)', '\(id)', 1, 2)"]
            + generations.enumerated().map { index, blob in
                "INSERT INTO gen_metadata VALUES (\(index), \(LinuxGemini5Tests.hex(blob)), \(blob.count))"
            }
    }

    private func t3Profile(_ fixture: UsageFixtureHome, instance: String = "antigravity") -> URL {
        AntigravityRoots.t3StateDirectory(home: fixture.home)
            .appendingPathComponent("providers/antigravity/\(AntigravityRoots.t3ProfileKey(instanceID: instance))/antigravity-acp/conversations")
    }

    private func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    @discardableResult
    private func write(_ folder: URL, _ rows: [String], id: String = conversation) throws -> URL {
        try makeFolder(folder)
        let file = folder.appendingPathComponent(id + ".db")
        try FixtureDatabases.create(file, wal: true, rows)
        return file
    }

    private func settings(_ fixture: UsageFixtureHome, authMethod: String) throws {
        let folder = AntigravityRoots.t3StateDirectory(home: fixture.home)
        try makeFolder(folder)
        let json = #"{"providerInstances":{"antigravity":{"driver":"antigravity","config":{"authMethod":"\#(authMethod)"}}}}"#
        // Written as T3 does: a new file renamed into place.
        let staged = folder.appendingPathComponent("settings.json.tmp")
        try Data(json.utf8).write(to: staged)
        _ = rename(staged.path, folder.appendingPathComponent("settings.json").path)
    }

    private func collector(_ fixture: UsageFixtureHome, dataDirectory: URL? = nil) -> CollectorUsageLedger {
        CollectorUsageLedger(.init(dataDirectory: dataDirectory ?? fixture.dataDirectory, environment: fixture.environment,
                                   homeURL: fixture.home, machineID: CollectorUsageLedgerTests.machineID,
                                   proposedInstallationID: CollectorUsageLedgerTests.installationID))
    }

    private func facts(_ ledger: CollectorUsageLedger) throws -> [UsageLedgerFact] {
        try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL)).facts.filter { $0.harness == .antigravity }
    }

    /// A whole second, at least one second after now.
    private static func nextSecond() -> Int { Int(Date().timeIntervalSince1970) + 1 }

    /// Waits until the wall clock is past `seconds` (+ the fixture's 250 ms).
    private static func waitPast(_ seconds: Int) {
        while Date().timeIntervalSince1970 < Double(seconds) + 0.5 { Thread.sleep(forTimeInterval: 0.05) }
    }

    private func key(_ fact: UsageLedgerFact) -> Int64? { fact.counts.outputTokens }

    // MARK: Finding 1 — the current sign-in never re-bills earlier calls

    func testChangingT3SignInNeverRebillsCallsMadeBeforeTheChange() throws {
        let fixture = try home()
        try settings(fixture, authMethod: "oauth-personal")
        let folder = t3Profile(fixture)
        try makeFolder(folder)
        let before = Self.nextSecond()
        let file = try write(folder, Self.rows([
            Self.generation(name: "Gemini 4 Neon", modelID: nil, at: before,
                            usage: Self.usage(input: 1_000, output: 11, response: "resp-1"),
                            retries: [Self.usage(input: 900, output: 12, response: "resp-2")]),
        ]))
        let ledger = collector(fixture)
        XCTAssertNil(ledger.runRound(now: Date().addingTimeInterval(30)).ledgerFailure)
        let first = try facts(ledger)
        XCTAssertEqual(first.count, 2)
        for fact in first {
            XCTAssertEqual(fact.provider, UsageBillingRouteRules.antigravityPlanProviderID, "made after the settings were written")
            XCTAssertEqual(fact.billingClass, .subscriptionIncluded)
        }

        // The owner switches the instance to an API key, then runs one more call.
        Self.waitPast(before)
        try settings(fixture, authMethod: "gemini-api-key")
        let after = Self.nextSecond()
        let writer = try FixtureDatabases.Writer(file)
        let later = Self.generation(name: "Gemini 4 Neon", modelID: nil, at: after,
                                    usage: Self.usage(input: 50, output: 13, response: "resp-3"))
        try writer.execute(["INSERT INTO gen_metadata VALUES (1, \(LinuxGemini5Tests.hex(later)), 1)"])
        writer.close()
        XCTAssertNil(ledger.runRound(now: Date().addingTimeInterval(60)).ledgerFailure)
        let second = Dictionary(uniqueKeysWithValues: try facts(ledger).map { (key($0) ?? -1, $0) })
        XCTAssertEqual(second.count, 3)
        for output: Int64 in [11, 12] {
            let fact = try XCTUnwrap(second[output])
            XCTAssertEqual(fact.provider, UsageBillingRouteRules.antigravityPlanProviderID, "a counted call keeps its route")
            XCTAssertEqual(fact.billingClass, .subscriptionIncluded)
            XCTAssertEqual(fact.sourceRevision, 0, "not rewritten")
        }
        XCTAssertEqual(second[13]?.provider, "google-ai-studio", "a call after the change is the API key's")
        XCTAssertEqual(second[13]?.billingClass, .meteredAPI)

        // A ledger that first reads these files now (a reinstall, another
        // build) cannot know how the earlier calls were signed in.
        let fresh = fixture.root.appendingPathComponent("data-fresh", isDirectory: true)
        try makeFolder(fresh)
        let other = collector(fixture, dataDirectory: fresh)
        XCTAssertNil(other.runRound(now: Date().addingTimeInterval(90)).ledgerFailure)
        let reread = Dictionary(uniqueKeysWithValues: try facts(other).map { (key($0) ?? -1, $0) })
        XCTAssertEqual(reread.count, 3)
        for output: Int64 in [11, 12] {
            XCTAssertEqual(reread[output]?.provider, AntigravityRoots.unknownRouteProviderID)
            XCTAssertEqual(reread[output]?.billingClass, .unknown, "never the method set after the call")
        }
        XCTAssertEqual(reread[13]?.provider, "google-ai-studio")
    }

    func testSignInEvidenceStartsAtTheSettingsChange() throws {
        let fixture = try home()
        let state = AntigravityRoots.t3StateDirectory(home: fixture.home)
        try makeFolder(state)
        let settingsURL = state.appendingPathComponent("settings.json")
        // No file: T3's defaults, held since the folder last changed.
        let absent = AntigravityRoots.t3SignIns(settingsURL: settingsURL)
        XCTAssertEqual(absent.instances, ["antigravity": .googleAccount])
        let folderChange = try XCTUnwrap(AntigravityRoots.changeTimeMs(path: state.path))
        XCTAssertEqual(absent.provenSinceMs, folderChange)

        try settings(fixture, authMethod: "gemini-api-key")
        let present = AntigravityRoots.t3SignIns(settingsURL: settingsURL)
        XCTAssertEqual(present.instances["antigravity"], .geminiAPIKey)
        let since = try XCTUnwrap(present.provenSinceMs)
        XCTAssertGreaterThanOrEqual(since, folderChange)

        // An old modification time does not move the evidence back: the
        // status-change time still records the restore.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
                                              ofItemAtPath: settingsURL.path)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(AntigravityRoots.t3SignIns(settingsURL: settingsURL).provenSinceMs), since)

        let root = AntigravityRoots.Root(origin: .t3Code, conversations: state, signIn: .geminiAPIKey, signInSinceMs: since)
        XCTAssertEqual(root.signIn(forCallAt: since), .geminiAPIKey)
        XCTAssertEqual(root.signIn(forCallAt: since - 1), .unknown)
        XCTAssertEqual(root.signIn(forCallAt: nil), .unknown, "a call without its own time proves nothing")
        XCTAssertEqual(AntigravityRoots.Root(origin: .t3Code, conversations: state, signIn: .geminiAPIKey, signInSinceMs: nil)
            .signIn(forCallAt: since), .unknown)

        // Unreadable settings prove nothing at all.
        try Data("not json".utf8).write(to: settingsURL)
        XCTAssertEqual(AntigravityRoots.t3SignIns(settingsURL: settingsURL), .init(instances: [:], provenSinceMs: nil))
    }

    // MARK: Finding 2 — a retry is never labelled with another call's model

    func testARetryOnAnotherModelIsNeverPricedAsTheEnclosingModel() throws {
        let fixture = try home()
        let folder = t3Profile(fixture)
        try makeFolder(folder)
        let at = Self.nextSecond()
        // A Neon call (model id 101) whose retry ran model 202, which no row
        // of this file names; and a call that records neither name nor id.
        try write(folder, Self.rows([
            Self.generation(name: "Gemini 4 Neon", modelID: 101, at: at,
                            usage: Self.usage(modelID: 101, input: 1_000, output: 21, response: "resp-a"),
                            retries: [Self.usage(modelID: 202, input: 1_000, output: 22, response: "resp-b")]),
            Self.generation(name: nil, modelID: nil, at: at + 1, usage: Self.usage(input: 500, output: 23, response: "resp-c")),
        ]))
        let ledger = collector(fixture)
        XCTAssertNil(ledger.runRound(now: Date().addingTimeInterval(30)).ledgerFailure)
        let byOutput = Dictionary(uniqueKeysWithValues: try facts(ledger).map { (key($0) ?? -1, $0) })
        XCTAssertEqual(byOutput.count, 3)
        let neon = try XCTUnwrap(byOutput[21])
        XCTAssertEqual(neon.model, "gemini-4-neon")
        XCTAssertNotNil(UsagePricingResolution.apiEquivalent(provider: neon.provider, billing: neon.billingClass,
                                                             model: neon.model, counts: neon.counts), "control: priced")
        for output: Int64 in [22, 23] {
            let fact = try XCTUnwrap(byOutput[output])
            XCTAssertEqual(fact.model, HermesLedgerDimensions.unspecifiedModel, "no model recorded for this call")
            XCTAssertNil(UsagePricingResolution.apiEquivalent(provider: fact.provider, billing: fact.billingClass,
                                                              model: fact.model, counts: fact.counts),
                         "never priced as another call's model")
        }
    }

    func testARetryTakesOnlyANameThisFileRecordsForItsOwnModelID() throws {
        let fixture = try home(now: UsageFixtureHome.defaultNow)
        let folder = fixture.root.appendingPathComponent("conversations", isDirectory: true)
        let at = Int(UsageFixtureHome.defaultNow.timeIntervalSince1970) - 600
        let neon = Self.generation(name: "Gemini 4 Neon", modelID: 101, at: at,
                                   usage: Self.usage(modelID: 101, input: 10, output: 1, response: "a"),
                                   retries: [Self.usage(modelID: 202, input: 10, output: 2, response: "b"),
                                             Self.usage(input: 10, output: 3, response: "c")])
        func models(_ extra: [[UInt8]], id: String) throws -> [String: String?] {
            let file = try write(folder, Self.rows([neon] + extra, id: id), id: id)
            guard case .conversation(let read) = AntigravityConversationReader.read(fileURL: file) else {
                XCTFail("expected a conversation"); return [:]
            }
            return Dictionary(uniqueKeysWithValues: read.records.map { ($0.key, $0.model) })
        }
        // The retry's id is named by another row of the same file: that name.
        let named = try models([Self.generation(name: "gemini-3.5-flash-lite", modelID: 202, at: at + 1,
                                                usage: Self.usage(modelID: 202, input: 5, output: 4, response: "d"))],
                               id: "eeeeeeee-0000-4000-8000-000000000001")
        XCTAssertEqual(named["r11:a"], "gemini-4-neon")
        XCTAssertEqual(named["r11:b"], "gemini-3.5-flash-lite")
        XCTAssertEqual(named["r11:c"], "gemini-4-neon", "a retry without its own id is the entry's call")
        // Two names for one id: none.
        let conflicting = try models([
            Self.generation(name: "gemini-3.5-flash-lite", modelID: 202, at: at + 1,
                            usage: Self.usage(modelID: 202, input: 5, output: 4, response: "d")),
            Self.generation(name: "gemini-4-carbon", modelID: 202, at: at + 2,
                            usage: Self.usage(modelID: 202, input: 5, output: 5, response: "e")),
        ], id: "eeeeeeee-0000-4000-8000-000000000002")
        XCTAssertEqual(conflicting["r11:b"], .some(nil))
        XCTAssertEqual(conflicting["r11:d"], "gemini-3.5-flash-lite", "a row's own name still labels its own call")
        // Not named anywhere: unknown.
        XCTAssertEqual(try models([], id: "eeeeeeee-0000-4000-8000-000000000003")["r11:b"], .some(nil))
    }

    // MARK: Finding 3 — T3's lifecycle reaches the Mac's rows

    private static let t3Now = ISO8601DateFormatter().date(from: "2026-11-14T10:30:00Z")!

    private func lifecycleRows() throws -> [String: PeerSession] {
        let fixture = try home(now: UsageFixtureHome.defaultNow)
        let state = AntigravityRoots.t3StateDirectory(home: fixture.home)
        try makeFolder(state)
        typealias F = LinuxGemini5Tests
        try FixtureDatabases.create(state.appendingPathComponent("statev2.sqlite"), wal: true, F.t3Schema + [
            F.providerThread(1), F.run(1, ordinal: 1, status: "completed"), F.run(1, ordinal: 2, status: "running"), F.session(1),
            F.providerThread(2), F.run(2, ordinal: 1, status: "running"), F.session(2),
            "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('q', 't2', 'n', NULL, 'approval', 'pending', 'x', NULL, '{}')",
            F.providerThread(3, status: "idle"), F.run(3, ordinal: 1, status: "completed"), F.session(3, status: "ready"),
            F.providerThread(4), F.run(4, ordinal: 1, status: "failed"), F.session(4),
            F.providerThread(5, status: "idle"), F.run(5, ordinal: 1, status: "completed"), F.session(5, status: "stopped"),
            F.providerThread(6, status: "idle"), F.session(6, status: "ready"),
        ])
        let processes = FixedProcessTable([CollectorProcess(pid: 100, executablePath: "/usr/local/bin/visualizer-collector"),
                                           CollectorProcess(pid: 200, executablePath: "/opt/fixture/bin/agy")])
        let reading = try AntigravityCollector.standard(home: fixture.home).collect(processes: processes, now: Self.t3Now)
        // Collector state.json → the peer wire → the Mac's decode.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let raw = try encoder.encode(CollectorState(machineName: "Fixture", generatedAt: Self.t3Now, sessions: reading.sessions))
        let wire = try NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")
        let decoded = try PeerState.decode(wire).sessions
        // The wire pseudonymizes ids and leaves out ended rows, keeping the
        // order: pair each published row with the thread it came from.
        let published = reading.sessions.filter { $0.status != "dead" }
        XCTAssertEqual(decoded.count, published.count)
        XCTAssertEqual(published.map(\.id), [1, 2, 3, 4, 6].map(LinuxGemini5Tests.native))
        return Dictionary(uniqueKeysWithValues: zip(published.map(\.id), decoded).map { ($0, $1) })
    }

    private static let published = [1, 2, 3, 4, 6]

    func testAnApprovalPromptAndACompletedRunReadDifferentlyOnTheMac() throws {
        let rows = try lifecycleRows()
        let labels = Self.published.map { rows[LinuxGemini5Tests.native($0)]?.liveSnapshot.availabilityLabel }
        XCTAssertEqual(labels, ["Working", "Waiting for you", "Completed", "Failed", "Idle"])
        XCTAssertNotEqual(labels[1], labels[2], "an approval prompt is not its completion")
    }

    func testTheLifecycleIsAProjectedValueTheMacRowsRead() throws {
        let rows = try lifecycleRows()
        XCTAssertEqual(Self.published.map { rows[LinuxGemini5Tests.native($0)]?.lifecycle },
                       [.working, .waiting, .finished, .failed, .idle])
        // The row label the native peer rows show (PeerSessionsView).
        XCTAssertEqual(Self.published.map { rows[LinuxGemini5Tests.native($0)].flatMap(PeerRules.lifecycleLabel) },
                       [nil, "Waiting for you", "Completed", "Failed", "Idle"])
        // The roster status older readers use is unchanged.
        XCTAssertEqual(Self.published.map { rows[LinuxGemini5Tests.native($0)]?.status },
                       ["working", "available", "available", "available", "available"])
        // An ended thread's row stays "Ended", lifecycle or not.
        var ended = try JSONDecoder().decode(PeerSession.self, from: Data(#"{"id":"e","status":"dead","lifecycle":"ended"}"#.utf8))
        XCTAssertEqual(ended.lifecycle, .ended)
        XCTAssertNil(PeerRules.lifecycleLabel(ended))
        ended.lifecycle = .waiting
        XCTAssertNil(PeerRules.lifecycleLabel(ended), "dead is never refined")

        // Only known values cross the wire; a wrong type decodes as absent.
        let odd = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "generatedAt": "2026-11-14T10:30:00Z",
            "sessions": [["id": "x", "provider": "antigravity", "status": "available", "lifecycle": "bogus"],
                         ["id": "y", "provider": "antigravity", "status": "available", "lifecycle": "waiting"]]])
        let projected = try JSONSerialization.jsonObject(with: NetworkStateProjection.encode(odd, platform: "linux")) as? [String: Any]
        let projectedRows = try XCTUnwrap(projected?["sessions"] as? [[String: Any]])
        // Ids are pseudonymized on the wire; the order is kept.
        XCTAssertEqual(projectedRows.count, 2)
        XCTAssertNil(projectedRows.first?["lifecycle"])
        XCTAssertEqual(projectedRows.last?["lifecycle"] as? String, "waiting")
        let typed = try JSONDecoder().decode(PeerSession.self, from: Data(#"{"id":"z","status":"available","lifecycle":5}"#.utf8))
        XCTAssertNil(typed.lifecycle)
        XCTAssertEqual(typed.liveSnapshot.availabilityLabel, "Available")

        // An unknown or agents-busy status is never turned into a lifecycle claim.
        XCTAssertNil(SessionLifecycle.availabilityLabel(status: "unknown", operationalState: "unknown", lifecycle: .waiting))
        XCTAssertNil(SessionLifecycle.availabilityLabel(status: "available", operationalState: "agentsWorking", lifecycle: .idle))
    }

    // MARK: Finding 4 — the Mac path: its own lane, and reports that read it

    private func appSource(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/" + relative), encoding: .utf8)
    }

    func testTheMacLedgerRoundRunsTheAntigravityLane() throws {
        // The Mac's ledger round (Mac-only file, checked as source here): the
        // same Core lane the collector runs, with this Mac's home.
        let round = try appSource("Services/CLILedgerIngestionService.swift")
        XCTAssertTrue(round.contains("AntigravityLedgerIngestion.run(home: registry.homeURL, store: store,"), "the Mac reads its own agy files")
        // Every Mac read of the ledger (reports, history, the agent CLI's
        // series, budgets) takes this one list.
        let reports = try appSource("Services/UsageReportCoordinator.swift")
        XCTAssertTrue(reports.contains("+ AntigravityRoots.measurementSources"))
    }

    func testAntigravityUsageIsReadByReportsHistoryAndQueries() throws {
        for source in [AntigravityRoots.t3MeasurementSource, AntigravityRoots.cliMeasurementSource] {
            XCTAssertTrue(UsageLedgerMeasurementSources.supported.contains(source), source)
            XCTAssertTrue(UsageHistoryPublication.sources.contains(source), source)
        }
        // The collector's history document carries the calls (the Mac's
        // publisher builds the same document from the same list).
        let fixture = try home()
        let folder = AntigravityRoots.cliConversations(home: fixture.home)
        try write(folder, Self.rows([Self.generation(name: "Gemini 4 Neon", modelID: nil, at: Self.nextSecond(),
                                                     usage: Self.usage(input: 4_000, output: 1_000, response: "h"))]))
        let ledger = collector(fixture)
        let outcome = ledger.runRound(now: Date().addingTimeInterval(30))
        XCTAssertNil(outcome.ledgerFailure)
        XCTAssertNil(outcome.historyFailure)
        let data = try Data(contentsOf: fixture.dataDirectory.appendingPathComponent(UsageHistoryDocument.fileName))
        let history = try DesktopUsageAnalytics(data: data)
        let now = Date().addingTimeInterval(30)
        XCTAssertEqual(history.present(.init(metric: .tokens), now: now).rangeTotal, 5_000)
        XCTAssertEqual(history.present(.init(metric: .calls), now: now).rangeTotal, 1)
    }
}
