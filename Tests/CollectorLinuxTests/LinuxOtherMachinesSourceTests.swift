import XCTest
import Foundation
@testable import ClaudeVisualizerCore

/// #138, PR #219 review pass 2: WHICH machine is the first one was decided
/// from its label (the one wire-labelled machine). A label is text, not
/// identity: an unnamed added Mac is imported under the same wire label, so
/// with the first machine offline its usage took the first machine's name,
/// and with both imported the first machine was never named. The import call
/// knows its connection; it records it (`machine_import.source.*`) and every
/// surface selects by it. Real `PeerUsageExchange` imports, Core only, so it
/// runs on Linux. (Named to sort after `LinuxCompat*`.)
final class LinuxOtherMachinesSourceTests: XCTestCase {
    private let local = "mac-local"
    private let source = HermesLedgerMeasurementSource.sessionModelUsage
    private let day = "2026-11-12"
    private let now = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(12 * 3600)
    private let addedA = "m0000000000a1"
    private let addedB = "m0000000000b2"
    private let addedC = "m0000000000c3"

    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz219r2-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func facts(installation: String, prefix: String, tokens: [Int64]) throws -> [UsageLedgerFact] {
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        return try tokens.enumerated().map { i, count in
            UsageLedgerFact(installationID: installation, measurementSource: source, sourceEventID: "\(prefix)-\(i)", sourceRevision: 0,
                harness: UsageHarness(rawValue: "hermes")!, profileID: "profile-\(i)", projectID: nil, childSessionID: "\(prefix)-session-\(i)",
                provider: "fixture", model: "fixture", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: day, counts: .init(totalTokens: count),
                money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1_000_000))], sourceAtMs: ms, observedAtMs: ms)
        }
    }

    /// This Mac's ledger with its own usage.
    private func makeStore(_ root: URL) throws -> (path: String, store: UsageLedgerStore) {
        let path = root.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: path)
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: local, createdAtMs: 0)
        _ = try store.apply(facts: try facts(installation: "local", prefix: "local", tokens: [500]))
        return (path, store)
    }

    /// One machine's shared-usage body as its listener serves it (no name).
    private func body(_ platformUUID: String, tokens: [Int64]) throws -> Data {
        let machine = UsageLedgerMachineIdentity.machineID(platformUUID: platformUUID)
        let installation = HermesLedgerInstallationIdentity.installationID(machineID: machine)
        return try PeerUsageExchange.encode(PeerUsageExchange.Document(
            installationID: installation, machineID: machine, machineName: nil,
            ledgerSchema: UsageLedgerStore.currentSchemaVersion,
            facts: try facts(installation: installation, prefix: platformUUID, tokens: tokens)))
    }

    /// The app's import of one body, as `SessionScanner.importPeerUsage` makes it.
    @discardableResult
    private func importBody(_ data: Data, into store: UsageLedgerStore, label: String? = nil,
                            source: UsageLedgerMachineImport.Source?, at nowMs: Int64 = 1_000) -> PeerUsageExchange.ImportResult {
        PeerUsageExchange.importDocument(body: data, store: store, localMachineID: local, nowMs: nowMs,
                                         machineLabel: label, source: source)
    }

    /// The ledger machine key an import stored `platformUUID` under.
    private func machineKey(_ platformUUID: String, _ store: UsageLedgerStore) throws -> String {
        let machine = UsageLedgerMachineIdentity.machineID(platformUUID: platformUUID)
        let installation = HermesLedgerInstallationIdentity.installationID(machineID: machine)
        let stored = try store.metadataValues(withPrefix: UsageLedgerMachineImport.labelMetadataPrefix).map(\.0)
        let key = stored.first { $0 == installation || $0 == PeerUsageExchange.pseudonym("installation", installation) }
        return try XCTUnwrap(try key.flatMap { try store.installationMachineID($0) }, "no import of \(platformUUID)")
    }

    private func reportLabels(_ store: UsageLedgerStore, keys: [String], firstName: String?) throws -> [String: String] {
        UsageReportMachineNames(machineKeys: [local] + keys, imported: try UsageLedgerMachineImport.importedMachines(store: store),
                                localMachineID: local, localName: nil, firstMachineName: firstName).labels
    }

    private func markers(_ store: UsageLedgerStore) throws -> [String] {
        try (store.metadataValues(withPrefix: UsageLedgerMachineImport.sourceMetadataPrefix)
            + store.metadataValues(withPrefix: UsageLedgerMachineImport.slotMetadataPrefix)).map { "\($0.0)=\($0.1)" }
    }

    // MARK: - Finding 1: a label is not the first machine

    func testAnUnnamedAddedMacWithUsageNeverTakesTheFirstMachinesName() throws {
        try fixture { root in
            let (_, store) = try makeStore(root)
            defer { store.close() }
            // The first machine ("Studio") has no usage to share: nothing imported, nothing recorded.
            XCTAssertEqual(importBody(try body("first-machine", tokens: []), into: store, source: .first), .refused("nothing_to_import"))
            XCTAssertEqual(try markers(store), [])
            // An added Mac with no name given here: stored under the wire label too.
            guard case .imported = importBody(try body("added-machine", tokens: [200]), into: store,
                                              source: .added(addedA)) else { return XCTFail("added import") }
            let added = try machineKey("added-machine", store)
            XCTAssertEqual(try UsageLedgerMachineImport.importedMachineNames(store: store), [added: "Other Mac"],
                           "the stored label alone looks exactly like the first machine's")
            let labels = try reportLabels(store, keys: [added], firstName: "Studio")
            XCTAssertEqual(labels[added], "Other machine", "the added Mac is never named after the first machine")
            XCTAssertFalse(labels.values.contains("Studio"))
        }
    }

    func testWithBothImportedTheFirstIsNamedAndTheUnnamedAddedMacIsNot() throws {
        try fixture { root in
            let (path, store) = try makeStore(root)
            importBody(try body("first-machine", tokens: [100, 100, 100]), into: store, source: .first)
            importBody(try body("added-machine", tokens: [200]), into: store, source: .added(addedA))
            let first = try machineKey("first-machine", store), added = try machineKey("added-machine", store)
            store.close()
            let imported = UsageLedgerMachineImport.importedMachines(ledgerPath: path)
            XCTAssertEqual(imported.labels, [first: "Other Mac", added: "Other Mac"], "two identical stored labels")
            XCTAssertEqual(imported.sources, [first: "first", added: "added:" + addedA])
            XCTAssertEqual(imported.firstMachine, first)
            let names = UsageReportMachineNames(machineKeys: [local, first, added], imported: imported,
                                                localMachineID: local, localName: nil, firstMachineName: "Studio")
            XCTAssertEqual(names.labels, [local: "This Mac", first: "Studio", added: "Other machine"])
            XCTAssertEqual(names.displayNames, [first: "Studio", added: "Other Mac"], "the notes' names: the added Mac keeps its label")
        }
    }

    // MARK: - Rows imported before this build

    func testLegacyRowsStayUnnamedUntilOneFirstConnectionImportRecordsThem() throws {
        try fixture { root in
            let (path, store) = try makeStore(root)
            let first = try body("first-machine", tokens: [100, 100, 100])
            // As the installed release imported it: no connection recorded.
            importBody(first, into: store, source: nil)
            let key = try machineKey("first-machine", store)
            XCTAssertEqual(try markers(store), [], "nothing recorded without a connection")
            XCTAssertEqual(try reportLabels(store, keys: [key], firstName: "Studio")[key], "Other machine",
                           "no marker: unnamed, exactly as before (never back-filled from the label)")

            let history = root.appendingPathComponent(UsageHistoryDocument.fileName)
            let lane = UsageHistoryPublication(ledgerURL: URL(fileURLWithPath: path), fileURL: history, sources: [source],
                                               localMachineID: local, firstMachineName: { "Studio" })
            XCTAssertTrue(lane.refresh(now: now))
            XCTAssertEqual(try seriesLabels(Data(contentsOf: history)), ["Other machine", "This Mac"])
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(120)), "settled")

            // The machine's usage has not changed: the import is `unchanged`,
            // and it still records the connection.
            XCTAssertEqual(importBody(first, into: store, source: .first, at: 2_000), .unchanged(label: "Other Mac"))
            XCTAssertEqual(try reportLabels(store, keys: [key], firstName: "Studio")[key], "Studio")
            XCTAssertEqual(importBody(first, into: store, source: .first, at: 3_000), .unchanged(label: "Other Mac"))
            store.close()
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(240)), "the marker is ledger content: the history rebuilds")
            let data = try Data(contentsOf: history)
            XCTAssertEqual(try seriesLabels(data), ["Studio", "This Mac"])
            XCTAssertEqual(try series(data).first { $0["label"] as? String == "Studio" }?["source"] as? String, "first")
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(360)), "an equal marker is no change")
        }
    }

    // MARK: - A re-paired first connection

    func testARepairedFirstConnectionNamesOnlyTheMachineItDeliveredLast() throws {
        try fixture { root in
            let (_, store) = try makeStore(root)
            defer { store.close() }
            let a = try body("first-machine-a", tokens: [100]), b = try body("first-machine-b", tokens: [150])
            importBody(a, into: store, source: .first, at: 1_000)
            importBody(b, into: store, source: .first, at: 2_000)
            let keyA = try machineKey("first-machine-a", store), keyB = try machineKey("first-machine-b", store)
            var imported = try UsageLedgerMachineImport.importedMachines(store: store)
            XCTAssertEqual(imported.sources, [keyA: UsageLedgerMachineImport.replacedSource, keyB: "first"])
            var labels = try reportLabels(store, keys: [keyA, keyB], firstName: "Studio")
            XCTAssertEqual(labels[keyB], "Studio", "the machine the first connection delivered last")
            XCTAssertEqual(labels[keyA], "Other machine", "the earlier one keeps its stored label")
            // Paired back: the first connection delivers A again.
            importBody(a, into: store, source: .first, at: 3_000)
            imported = try UsageLedgerMachineImport.importedMachines(store: store)
            XCTAssertEqual(imported.firstMachine, keyA)
            labels = try reportLabels(store, keys: [keyA, keyB], firstName: "Studio")
            XCTAssertEqual(labels[keyA], "Studio")
            XCTAssertEqual(labels[keyB], "Other machine")
            // An added connection re-paired the same way: only its latest machine is its own.
            importBody(try body("added-machine-c", tokens: [10]), into: store, source: .added(addedA))
            importBody(try body("added-machine-d", tokens: [20]), into: store, source: .added(addedA))
            imported = try UsageLedgerMachineImport.importedMachines(store: store)
            XCTAssertEqual(imported.sources[try machineKey("added-machine-c", store)], UsageLedgerMachineImport.replacedSource)
            XCTAssertEqual(imported.sources[try machineKey("added-machine-d", store)], "added:" + addedA)
        }
    }

    // MARK: - Failed imports, and the installed release's reader

    func testARefusedOrFailedImportRecordsNothing() throws {
        try fixture { root in
            let (_, store) = try makeStore(root)
            defer { store.close() }
            XCTAssertEqual(importBody(Data("not a document".utf8), into: store, source: .first), .refused("unreadable"))
            XCTAssertEqual(importBody(try body("empty-machine", tokens: []), into: store, source: .first), .refused("nothing_to_import"))
            // This Mac's own document sent back: refused as its own data.
            let own = try PeerUsageExchange.encode(PeerUsageExchange.Document(
                installationID: "local", machineID: local, machineName: nil, ledgerSchema: UsageLedgerStore.currentSchemaVersion,
                facts: try facts(installation: "local", prefix: "echo", tokens: [5])))
            XCTAssertEqual(importBody(own, into: store, source: .added(addedA)), .refused("own_data"))
            XCTAssertEqual(try markers(store), [], "nothing recorded by a refused import")

            // A commit that fails inside its transaction (the installation is
            // already another machine's) rolls back with everything else: the
            // markers stay as the last successful import left them.
            importBody(try body("first-machine", tokens: [100]), into: store, source: .first)
            let recorded = try markers(store)
            XCTAssertEqual(recorded.count, 2)
            let installation = try XCTUnwrap(try store.metadataValues(withPrefix: UsageLedgerMachineImport.labelMetadataPrefix).first?.0)
            let fact = UsageLedgerMachineImport.rekey(try facts(installation: "x", prefix: "moved", tokens: [1])[0], installationID: installation)
            let plan = UsageLedgerMachineImport.Plan(installationID: installation, machineID: "mac-elsewhere", label: "Elsewhere",
                                                     contentDigest: "another-digest", facts: [fact], summary: .init())
            XCTAssertThrowsError(try store.importMachinePlan(plan, importedAtMs: 5_000, live: true, source: .added(addedA)))
            XCTAssertEqual(try markers(store), recorded, "a failed import records nothing")
            XCTAssertNil(UsageLedgerMachineImport.Source.added("primary"), "the first connection is never an added one")
            XCTAssertNil(UsageLedgerMachineImport.Source.added("../x"), "an id the list would never use records nothing")
            XCTAssertNil(UsageLedgerMachineImport.Source(rawValue: "added:nope"))
            XCTAssertEqual(UsageLedgerMachineImport.Source(rawValue: "added:" + addedA), .added(addedA))
            XCTAssertEqual(UsageLedgerMachineImport.Source(connectionID: PeerConnectionList.primaryID), .first)
        }
    }

    /// The release installed today reads `machine_import.label.<installation>`
    /// as every imported machine's name (`importedMachineNames`, unchanged).
    /// The new keys sit outside that prefix: its output is the labels only.
    func testTheInstalledReleasesNameReaderSeesOnlyLabels() throws {
        try fixture { root in
            let (_, store) = try makeStore(root)
            defer { store.close() }
            importBody(try body("first-machine", tokens: [100]), into: store, source: .first)
            importBody(try body("added-machine", tokens: [200]), into: store, label: "Travel Mac", source: .added(addedA))
            let first = try machineKey("first-machine", store), added = try machineKey("added-machine", store)
            XCTAssertEqual(try UsageLedgerMachineImport.importedMachineNames(store: store), [first: "Other Mac", added: "Travel Mac"])
            let underLabelPrefix = try store.metadataValues(withPrefix: "machine_import.label.")
            XCTAssertEqual(underLabelPrefix.map(\.1).sorted(), ["Other Mac", "Travel Mac"], "no marker is read as a name")
            XCTAssertEqual(try markers(store).count, 4, "two source markers, two connection pointers")
            XCTAssertFalse(UsageLedgerMachineImport.sourceMetadataPrefix.hasPrefix(UsageLedgerMachineImport.labelMetadataPrefix))
            XCTAssertFalse(UsageLedgerMachineImport.slotMetadataPrefix.hasPrefix(UsageLedgerMachineImport.labelMetadataPrefix))
            // The rollup's label key (completed report reads) is unchanged by the markers.
            XCTAssertEqual(try store.metadataValues(withPrefix: "machine_import.label.").count, 2)
        }
    }

    // MARK: - Finding 3: the display-name policy

    func testASettingsNameWithASlashNamesTheReportNotesAndHistory() throws {
        let name = "Studio / <Lab>"
        XCTAssertEqual(PeerMachineName.sanitized(name), name, "Settings accepts it")
        XCTAssertNil(UsageLedgerMachineImport.cleanLabel(name), "the stored-label policy does not")
        XCTAssertEqual(PeerMachineNaming.knownFirstMachineName(name), name)
        XCTAssertEqual(PeerMachineNaming.knownFirstMachineName("  Studio / Lab  "), "Studio / Lab")
        for placeholder in ["Other Mac", "Other machine", "Other machines", "This Mac", "", "   "] {
            XCTAssertNil(PeerMachineNaming.knownFirstMachineName(placeholder), placeholder)
        }
        XCTAssertNil(PeerMachineNaming.knownFirstMachineName("/srv/accounts/fixture"), "a path is never a name")
        try fixture { root in
            let (path, store) = try makeStore(root)
            importBody(try body("first-machine", tokens: [100, 100, 100]), into: store, source: .first)
            let first = try machineKey("first-machine", store)
            store.close()
            var reportSource = UsageReportLedgerSource(ledgerPath: path, measurementSources: [source])
            let home = root.appendingPathComponent("home")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            reportSource.sessionMetadata = UsageSessionMetadata(home: home, minimumInterval: 0)
            let model = try reportSource.readModel(scope: .local(installation: "test"),
                                                   period: try UsageReportPeriod(grain: .day, key: day), now: now)
            let names = UsageReportMachineNames(machineKeys: UsageReportMachineNames.machineKeys(of: model),
                                                imported: UsageLedgerMachineImport.importedMachines(ledgerPath: path),
                                                localMachineID: local, localName: nil, firstMachineName: name)
            XCTAssertEqual(names.labels[first], name, "the report's Machines row")
            let snapshot = UsageReportPresentationSnapshot(model: model, details: nil, previousSummary: nil, sessionLabels: [:],
                                                           machineLabels: names.labels, localMachineID: local)
            let table = try XCTUnwrap(snapshot.allTables.first { $0.dimension == .machine })
            XCTAssertEqual(table.rows.first { $0.key == first }.flatMap { table.labels[$0.id]?.title }, name)
            let notes = UsageReportsPresentation.importedMachineNotes(for: model, importedMachineNames: names.displayNames)
            XCTAssertTrue(notes.contains { $0.hasPrefix("\(name): imported from its own usage ledger") }, "\(notes)")

            let history = root.appendingPathComponent(UsageHistoryDocument.fileName)
            let lane = UsageHistoryPublication(ledgerURL: URL(fileURLWithPath: path), fileURL: history, sources: [source],
                                               localMachineID: local, firstMachineName: { name })
            XCTAssertTrue(lane.refresh(now: now))
            XCTAssertEqual(try seriesLabels(Data(contentsOf: history)), ["Studio / <Lab>", "This Mac"])
            let web = try webHistory(history)
            XCTAssertEqual(try seriesLabels(web), ["Studio / <Lab>", "This Mac"], "/api/usage-history keeps it")
            let desktop = try DesktopUsageAnalytics(data: Data(contentsOf: history), localMachineName: nil)
            XCTAssertEqual((desktop.series[.machine] ?? []).map(\.label).sorted(), ["Studio / <Lab>", "This Mac"])
        }
    }

    // MARK: - Finding 2: the web page selects a tab's history by connection

    /// First machine "Studio" 300 tokens, an added machine also named
    /// "Studio" 200 tokens, two added machines both named "Twin" (50, 70).
    /// The history and the dashboard payload carry each one's connection;
    /// `dashboard/test_history_machine_sources.mjs` runs the page's own
    /// helpers over the committed copy of both.
    func testEachMachineTabSelectsItsOwnHistoryWhenNamesAreEqual() throws {
        try fixture { root in
            let (path, store) = try makeStore(root)
            importBody(try body("first-machine", tokens: [100, 100, 100]), into: store, source: .first)
            importBody(try body("added-studio", tokens: [200]), into: store, label: "Studio", source: .added(addedA))
            importBody(try body("added-twin-b", tokens: [50]), into: store, label: "Twin", source: .added(addedB))
            importBody(try body("added-twin-c", tokens: [70]), into: store, label: "Twin", source: .added(addedC))
            let keys = try ["first-machine", "added-studio", "added-twin-b", "added-twin-c"].map { try machineKey($0, store) }
            store.close()

            let history = root.appendingPathComponent(UsageHistoryDocument.fileName)
            let lane = UsageHistoryPublication(ledgerURL: URL(fileURLWithPath: path), fileURL: history, sources: [source],
                                               localMachineID: local, firstMachineName: { "Studio" })
            XCTAssertTrue(lane.refresh(now: now))
            let web = try webHistory(history)
            let all = try series(web)
            XCTAssertEqual(all.compactMap { $0["label"] as? String }.sorted(), ["Studio", "Studio", "This Mac", "Twin", "Twin"])
            XCTAssertEqual(Set(all.compactMap { $0["source"] as? String }),
                           ["first", "added:" + addedA, "added:" + addedB, "added:" + addedC])
            XCTAssertNil(all.first { $0["label"] as? String == "This Mac" }?["source"], "this Mac has no connection")
            XCTAssertEqual(keys.count, 4)

            // The payload the page gets: each machine with its connection.
            let dashboard = try dashboardPayload()
            let machines = try XCTUnwrap(dashboard["machines"] as? [[String: Any]])
            XCTAssertEqual(machines.map { $0["name"] as? String }, ["This Mac", "Studio", "Studio", "Twin", "Twin"])
            XCTAssertEqual(machines.map { $0["source"] as? String },
                           [nil, "first", "added:" + addedA, "added:" + addedB, "added:" + addedC])

            // Swift-side check of the same selection: each connection's series holds its own tokens.
            let slices = try XCTUnwrap(web.jsonObject["machines"] as? [String: Any])
            func tokens(_ source: String) throws -> Int64 {
                let key = try XCTUnwrap(all.first { $0["source"] as? String == source }?["key"] as? String)
                let days = ((slices[key] as? [String: Any])?["days"] as? [[String: Any]]) ?? []
                return days.reduce(0) { $0 + ((($1["total"] as? [NSNumber])?.first)?.int64Value ?? 0) }
            }
            XCTAssertEqual(try tokens("first"), 300)
            XCTAssertEqual(try tokens("added:" + addedA), 200)
            XCTAssertEqual(try tokens("added:" + addedB), 50)
            XCTAssertEqual(try tokens("added:" + addedC), 70)

            // The committed copy the page's own helpers read.
            let fixture: [String: Any] = [
                "history": ["dimensions": ["machine": (web.jsonObject["dimensions"] as? [String: Any])?["machine"] ?? [:]],
                            "machines": slices],
                "dashboard": ["machines": machines.map { machine in machine.filter { $0.key != "state" } },
                              "machineIDs": dashboard["machineIDs"] ?? []],
            ]
            let url = LinuxFixtures.root.appendingPathComponent("history-machine-sources.json")
            if ProcessInfo.processInfo.environment["UPDATE_LINUX_COLLECTOR_FIXTURES"] == "1" {
                let bytes = try JSONSerialization.data(withJSONObject: fixture, options: [.prettyPrinted, .sortedKeys])
                try (bytes + Data("\n".utf8)).write(to: url)
            }
            let committed = try LinuxFixtures.jsonObject(try Data(contentsOf: url))
            XCTAssertEqual(NSDictionary(dictionary: fixture), committed,
                           "history-machine-sources.json is stale: rerun with UPDATE_LINUX_COLLECTOR_FIXTURES=1")
        }
    }

    private func dashboardPayload() throws -> [String: Any] {
        let stamp = ISO8601DateFormatter().string(from: Date())
        func wire(_ rows: Int) throws -> Data {
            let export: [String: Any] = ["schemaVersion": 1, "machineName": "Other Mac", "generatedAt": stamp, "updatedAt": stamp,
                                         "sessions": (0..<rows).map { ["id": "fixture-row-\($0)", "provider": "hermes", "status": "working"] }]
            return try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: export), platform: nil)
        }
        let localState = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "machineName": "This Mac",
                                                                     "generatedAt": stamp, "sessions": []] as [String: Any])
        let first = try wire(1)
        let response = DashboardLocalHTTP.respond(
            to: Data("GET /api/dashboard-state HTTP/1.1\r\nHost: 127.0.0.1:18077".utf8), peerIsLoopback: true,
            listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1", port: 18077, page: { _ in nil }, blobAsset: { _ in nil },
            legacyState: { nil }, stateSnapshot: { .data(localState) }, peerSnapshot: { (true, "live", first) },
            peerViewerLabel: { "Studio" },
            additionalPeers: { [
                .init(id: self.addedA, enabled: true, status: "live", state: try? wire(1), viewerLabel: "Studio"),
                .init(id: self.addedB, enabled: true, status: "live", state: try? wire(1), viewerLabel: "Twin"),
                .init(id: self.addedC, enabled: true, status: "live", state: try? wire(1), viewerLabel: "Twin"),
            ] })
        XCTAssertEqual(response.status, 200)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    // MARK: - Helpers

    private struct WebDocument { let data: Data; let jsonObject: [String: Any] }

    /// `/api/usage-history` as the app serves it.
    private func webHistory(_ history: URL) throws -> WebDocument {
        let response = DashboardLocalHTTP.respond(
            to: Data("GET /api/usage-history HTTP/1.1\r\nHost: 127.0.0.1:18077".utf8), peerIsLoopback: true,
            listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1", port: 18077, page: { _ in nil }, blobAsset: { _ in nil },
            legacyState: { nil }, historySnapshot: { (try? Data(contentsOf: history)).map(DashboardLocalHTTP.Snapshot.data) ?? .missing })
        XCTAssertEqual(response.status, 200)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        return WebDocument(data: response.body, jsonObject: object)
    }

    private func series(_ data: Data) throws -> [[String: Any]] {
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (((root["dimensions"] as? [String: Any])?["machine"] as? [String: Any])?["series"] as? [[String: Any]]) ?? []
    }
    private func series(_ document: WebDocument) throws -> [[String: Any]] { try series(document.data) }
    private func seriesLabels(_ data: Data) throws -> [String] { try series(data).compactMap { $0["label"] as? String }.sorted() }
    private func seriesLabels(_ document: WebDocument) throws -> [String] { try seriesLabels(document.data) }

    // MARK: - What one import says about names (#205)

    /// A machine's body: one fact per (project, profile) pair, names shared or not.
    private func namedBody(_ ids: [(project: String?, profile: String?)], shareNames: Bool, unreadable: Int = 0) throws -> Data {
        let machine = UsageLedgerMachineIdentity.machineID(platformUUID: "named-machine")
        let installation = HermesLedgerInstallationIdentity.installationID(machineID: machine)
        let base = try facts(installation: installation, prefix: "named", tokens: ids.map { _ in 100 })
        let facts = zip(base, ids).map { fact, id -> UsageLedgerFact in
            var fact = fact
            fact.projectID = id.project
            fact.profileID = id.profile
            return fact
        }
        let body = try PeerUsageExchange.encode(PeerUsageExchange.Document(
            installationID: installation, machineID: machine, machineName: nil,
            ledgerSchema: UsageLedgerStore.currentSchemaVersion, facts: facts, shareNames: shareNames))
        guard unreadable > 0 else { return body }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try PeerUsageExchange.inflateForTesting(body, limit: 1 << 20)) as? [String: Any])
        object["facts"] = try XCTUnwrap(object["facts"] as? [Any]) + Array(repeating: ["source": "x"], count: unreadable)
        return try PeerUsageExchange.deflateForTesting(try JSONSerialization.data(withJSONObject: object))
    }

    private func receipt(_ body: Data, _ store: UsageLedgerStore) -> PeerUsageExchange.ImportReceipt {
        PeerUsageExchange.importReceipt(body: body, store: store, localMachineID: local, nowMs: 1_000, source: .first)
    }

    func testAReceiptSaysWhichNamesArrived() throws {
        try fixture { root in
            let (_, store) = try makeStore(root)
            defer { store.close() }
            let both: [(project: String?, profile: String?)] = [("repo-a", "alpha"), ("repo-b", "beta")]

            let off = receipt(try namedBody(both, shareNames: false), store)
            XCTAssertEqual([off.projectNames, off.profileNames], [.noneReceived, .noneReceived])
            let on = receipt(try namedBody(both, shareNames: true), store)
            XCTAssertEqual([on.projectNames, on.profileNames], [.received, .received])
            // A path is never sent as a name, so one project stays unnamed.
            let partial = receipt(try namedBody([("repo-a", "alpha"), ("/srv/private", nil)], shareNames: true), store)
            XCTAssertEqual([partial.projectNames, partial.profileNames], [.partlyReceived, .received])
            // No id of a kind: nothing is said about its names.
            let profilesOnly = receipt(try namedBody([(nil, "alpha")], shareNames: true), store)
            XCTAssertNil(profilesOnly.projectNames)
            XCTAssertEqual(profilesOnly.profileNames, .received)
            XCTAssertEqual(profilesOnly.skippedFacts, 0)
        }
    }

    func testAnUnchangedOrRefusedImportStillSaysWhatItKnows() throws {
        try fixture { root in
            let (_, store) = try makeStore(root)
            defer { store.close() }
            let body = try namedBody([("repo-a", "alpha")], shareNames: true, unreadable: 2)
            let first = receipt(body, store)
            XCTAssertEqual(first.result, .imported(factCount: 1, label: "Other Mac", skippedFacts: 2))
            let again = receipt(body, store)
            XCTAssertEqual(again.result, .unchanged(label: "Other Mac"))
            XCTAssertEqual(again, .init(result: .unchanged(label: "Other Mac"), projectNames: .received,
                                        profileNames: .received, skippedFacts: 2), "the count is not lost when nothing is written")
            XCTAssertEqual(PeerUsageExchange.importDocument(body: body, store: store, localMachineID: local, nowMs: 2_000),
                           again.result, "the result-only call is the same import")
            XCTAssertEqual(receipt(Data("not zlib".utf8), store), .refused("unreadable"))
        }
    }
}
