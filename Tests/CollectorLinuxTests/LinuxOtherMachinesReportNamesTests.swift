import XCTest
import Foundation
@testable import ClaudeVisualizerCore

/// #138, PR #219 review pass 1: a named first machine still read "Other
/// machine" in usage reports. Its usage is imported under the wire's fixed
/// "Other Mac" (its document names no machine) and the ledger keeps months of
/// rows under that label, so the name is decided at DISPLAY time from the
/// first machine's current name, and nothing stored changes. Core-only, so it
/// runs on Linux. (Named to sort after `LinuxCompat*`.)
final class LinuxOtherMachinesReportNamesTests: XCTestCase {
    private let local = "mac-local"

    // MARK: - The one rule

    /// Stored labels plus the connection markers the imports recorded
    /// (`UsageLedgerMachineImport.importedMachines`): "mac-a" is the machine
    /// the first connection delivered.
    private func imported(_ labels: [String: String], first: String? = "mac-a") -> UsageLedgerMachineImport.ImportedMachines {
        UsageLedgerMachineImport.ImportedMachines(labels: labels, sources: first.map { [$0: "first"] } ?? [:])
    }

    private func labels(_ stored: UsageLedgerMachineImport.ImportedMachines, keys: [String], firstName: String?) -> [String: String] {
        UsageReportMachineNames(machineKeys: keys, imported: stored, localMachineID: local, localName: nil,
                                firstMachineName: firstName).labels
    }

    func testTheFirstConnectionsMachineShowsItsKnownNameElseOtherMachine() {
        let stored = imported(["mac-a": "Other Mac", "mac-c": "Travel Mac"])
        XCTAssertEqual(PeerMachineNaming.importedNames(stored, firstMachineName: "Studio"),
                       ["mac-a": "Studio", "mac-c": "Travel Mac"], "only the first connection's machine takes the name")
        XCTAssertEqual(PeerMachineNaming.importedNames(stored, firstMachineName: nil), stored.labels, "no name: unchanged")

        let keys = [local, "mac-a"]
        XCTAssertEqual(labels(stored, keys: keys, firstName: "Studio")["mac-a"], "Studio")
        XCTAssertEqual(labels(stored, keys: keys, firstName: nil)["mac-a"], "Other machine",
                       "no known name: the neutral label, as before")
        XCTAssertEqual(UsageReportDashboard.machineLabels(keys: keys, localMachineID: local, localName: nil,
                                                          importedNames: ["mac-a": "Other Mac"])["mac-a"],
                       "Other machine", "stored labels alone: as before")
        // A name that only ever means "no name" or "this Mac" is no name.
        for placeholder in ["Other Mac", "Other machine", "Other machines", "This Mac", "", "   "] {
            XCTAssertNil(PeerMachineNaming.knownFirstMachineName(placeholder), placeholder)
            XCTAssertEqual(labels(stored, keys: keys, firstName: placeholder)["mac-a"], "Other machine", placeholder)
        }
        XCTAssertEqual(PeerMachineNaming.knownFirstMachineName("  Studio  "), "Studio")
        // Round 2, finding 3: the Settings display-name policy, not the stored-label one.
        XCTAssertEqual(PeerMachineNaming.knownFirstMachineName("Studio / Lab"), "Studio / Lab")
        XCTAssertEqual(labels(stored, keys: keys, firstName: "Studio / Lab")["mac-a"], "Studio / Lab")
    }

    func testARenameChangesTheLabelNeverTheRowKey() {
        let stored = imported(["mac-a": "Other Mac", "mac-c": "Travel Mac"])
        let studio = UsageReportMachineNames(machineKeys: [local, "mac-a", "mac-c"], imported: stored,
                                             localMachineID: local, localName: nil, firstMachineName: "Studio")
        XCTAssertEqual(studio.labels, [local: "This Mac", "mac-a": "Studio", "mac-c": "Travel Mac"])
        let lab = studio.renamed("Lab")
        XCTAssertEqual(lab.labels, [local: "This Mac", "mac-a": "Lab", "mac-c": "Travel Mac"])
        XCTAssertEqual(Set(lab.labels.keys), Set(studio.labels.keys), "the same rows")
        XCTAssertEqual(lab.stored, stored, "nothing stored changes")
        XCTAssertEqual(lab.machineKeys, studio.machineKeys)
        XCTAssertTrue(lab.isNamed(for: "Lab"))
        XCTAssertFalse(lab.isNamed(for: "Studio"))
        XCTAssertTrue(lab.renamed(nil).isNamed(for: "This Mac"), "a placeholder is the same as no name")
        XCTAssertEqual(lab.renamed(nil).labels["mac-a"], "Other machine", "a name removed: back to the neutral label")
        // Canonically equal spellings are still a rename: the bytes differ.
        let composed = studio.renamed("Caf\u{00e9}")
        XCTAssertFalse(composed.isNamed(for: "Cafe\u{0301}"))
    }

    func testANameEqualToAnotherMachinesLabelKeepsTwoRows() {
        let names = UsageReportMachineNames(machineKeys: [local, "mac-a", "mac-b"],
                                            imported: imported(["mac-a": "Other Mac", "mac-b": "Studio"]),
                                            localMachineID: local, localName: nil, firstMachineName: "Studio")
        XCTAssertEqual(names.labels, [local: "This Mac", "mac-a": "Studio", "mac-b": "Studio"],
                       "two machines, two rows: keyed by the stored machine id, never merged by name")
    }

    func testTwoWireLabelledMachinesAreToldApartByTheirConnectionNeverByLabel() {
        // An added Mac with no name given here is imported under the same wire
        // label. Round 2: the import records which connection delivered each,
        // so the first machine is named and the added one is not.
        let both = ["mac-a": "Other Mac", "mac-b": "Other Mac"]
        var stored = UsageLedgerMachineImport.ImportedMachines(labels: both, sources: ["mac-a": "first", "mac-b": "added:m0000000000a1"])
        var named = labels(stored, keys: [local, "mac-a", "mac-b"], firstName: "Studio")
        XCTAssertEqual(named["mac-a"], "Studio")
        XCTAssertEqual(named["mac-b"], "Other machine")
        // The first machine has shared nothing yet: the added one alone is never named after it.
        stored = UsageLedgerMachineImport.ImportedMachines(labels: ["mac-b": "Other Mac"], sources: ["mac-b": "added:m0000000000a1"])
        XCTAssertEqual(labels(stored, keys: [local, "mac-b"], firstName: "Studio")["mac-b"], "Other machine")
        // Rows imported before the connection was recorded: neither is named.
        stored = UsageLedgerMachineImport.ImportedMachines(labels: both)
        XCTAssertEqual(PeerMachineNaming.importedNames(stored, firstMachineName: "Studio"), both)
        named = labels(stored, keys: [local, "mac-a", "mac-b"], firstName: "Studio")
        XCTAssertEqual(named["mac-a"], "Other machine 1")
        XCTAssertEqual(named["mac-b"], "Other machine 2")
        XCTAssertNil(UsageLedgerMachineImport.ImportedMachines(labels: ["mac-a": "Other Mac"]).firstMachine)
    }

    func testTheSharedNameChangesOnlyOnARealChangeAndSaysSo() {
        let center = NotificationCenter()
        let name = FirstMachineName()
        var posts = 0
        let observer = center.addObserver(forName: FirstMachineName.didChange, object: name, queue: nil) { _ in posts += 1 }
        defer { center.removeObserver(observer) }
        XCTAssertNil(name.current)
        XCTAssertFalse(name.update(nil, center: center), "unknown stays unknown")
        XCTAssertTrue(name.update(" Studio ", center: center))
        XCTAssertEqual(name.current, "Studio")
        XCTAssertFalse(name.update("Studio", center: center), "a snapshot with the same name is no change")
        XCTAssertTrue(name.update("Lab", center: center))
        XCTAssertTrue(name.update("Other machine", center: center), "a placeholder clears the name")
        XCTAssertNil(name.current)
        XCTAssertEqual(posts, 3)
    }

    // MARK: - A real ledger: the report and the history after a cached read

    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz219-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private let source = HermesLedgerMeasurementSource.sessionModelUsage
    private let day = "2026-11-12"
    private let now = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(12 * 3600)

    private func facts(installation: String, prefix: String, tokens: Int64) throws -> [UsageLedgerFact] {
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        return try (0..<3).map { i in
            UsageLedgerFact(installationID: installation, measurementSource: source, sourceEventID: "\(prefix)-\(i)", sourceRevision: 0,
                harness: UsageHarness(rawValue: "hermes")!, profileID: "profile-\(i)", projectID: nil, childSessionID: "\(prefix)-session-\(i)",
                provider: "fixture", model: "fixture", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: day, counts: .init(totalTokens: tokens),
                money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1_000_000))], sourceAtMs: ms, observedAtMs: ms)
        }
    }

    /// This Mac with its own usage, the FIRST machine imported over the live
    /// link (its document names no machine: stored as "Other Mac"), and an
    /// added machine imported under the name given to it here ("Studio").
    private struct Ledger { let path: String; let firstMachine: String; let added: String }
    private func makeLedger(_ root: URL) throws -> Ledger {
        let path = root.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: local, createdAtMs: 0)
        _ = try store.apply(facts: try facts(installation: "local", prefix: "local", tokens: 500))
        func importMachine(_ platformUUID: String, label: String?, tokens: Int64, source: UsageLedgerMachineImport.Source?) throws {
            let machine = UsageLedgerMachineIdentity.machineID(platformUUID: platformUUID)
            let installation = HermesLedgerInstallationIdentity.installationID(machineID: machine)
            let document = PeerUsageExchange.Document(installationID: installation, machineID: machine, machineName: nil,
                                                      ledgerSchema: UsageLedgerStore.currentSchemaVersion,
                                                      facts: try facts(installation: installation, prefix: platformUUID, tokens: tokens))
            let result = PeerUsageExchange.importDocument(body: try PeerUsageExchange.encode(document), store: store,
                                                          localMachineID: local, nowMs: 1_000, machineLabel: label, source: source)
            guard case .imported = result else { throw NSError(domain: "import \(platformUUID): \(result)", code: 1) }
        }
        // As the app imports them (PR #219 round 2): each records its connection.
        try importMachine("first-machine", label: nil, tokens: 300, source: .first)
        try importMachine("added-machine", label: "Studio", tokens: 200, source: .added("m0000000000a1"))
        // The ledger keys imported machines by their own (pseudonymous) ids.
        let stored = try UsageLedgerMachineImport.importedMachineNames(store: store)
        let first = try XCTUnwrap(stored.first { $0.value == PeerMachineNaming.wireLabel }?.key,
                                  "the first machine is stored under the wire label: \(stored)")
        let added = try XCTUnwrap(stored.first { $0.value == "Studio" }?.key)
        XCTAssertEqual(stored.count, 2)
        return Ledger(path: path, firstMachine: first, added: added)
    }

    private func machineTable(_ snapshot: UsageReportPresentationSnapshot) throws -> UsageReportPresentationSnapshot.Table {
        try XCTUnwrap(snapshot.allTables.first { $0.dimension == .machine }, "the report has a Machines breakdown")
    }

    func testAReportAlreadyReadTakesTheRenameWithoutAnotherRead() throws {
        try fixture { root in
            let ledger = try makeLedger(root)
            let stored = UsageLedgerMachineImport.importedMachines(ledgerPath: ledger.path)
            XCTAssertEqual(stored.labels, [ledger.firstMachine: "Other Mac", ledger.added: "Studio"], "what the ledger holds")
            XCTAssertEqual(stored.firstMachine, ledger.firstMachine)
            var reportSource = UsageReportLedgerSource(ledgerPath: ledger.path, measurementSources: [source])
            let home = root.appendingPathComponent("home")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            reportSource.sessionMetadata = UsageSessionMetadata(home: home, minimumInterval: 0)
            let model = try reportSource.readModel(scope: .local(installation: "test"),
                                                   period: try UsageReportPeriod(grain: .day, key: day), now: now)
            XCTAssertEqual(Set(UsageReportMachineNames.machineKeys(of: model)), [local, ledger.firstMachine, ledger.added])

            // The read, named with the first machine's name as it is now.
            let named = UsageReportMachineNames(machineKeys: UsageReportMachineNames.machineKeys(of: model), imported: stored,
                                                localMachineID: local, localName: nil, firstMachineName: "Studio")
            let before = try machineTable(UsageReportPresentationSnapshot(model: model, details: nil, previousSummary: nil,
                                                                          sessionLabels: [:], machineLabels: named.labels,
                                                                          localMachineID: local))
            func title(_ table: UsageReportPresentationSnapshot.Table, _ key: String) -> String? {
                table.rows.first { $0.key == key }.flatMap { table.labels[$0.id]?.title }
            }
            XCTAssertEqual(title(before, ledger.firstMachine), "Studio", "a named first machine is never 'Other machine'")
            XCTAssertEqual(title(before, ledger.added), "Studio", "the added machine keeps its own name")
            XCTAssertEqual(before.rows.count, 3, "a name equal to another machine's label keeps both rows")

            // The ledger is gone: whatever follows cannot read it.
            try FileManager.default.removeItem(atPath: ledger.path)
            let renamed = named.renamed("Lab")
            let after = try machineTable(UsageReportPresentationSnapshot(model: model, details: nil, previousSummary: nil,
                                                                         sessionLabels: [:], machineLabels: renamed.labels,
                                                                         localMachineID: local))
            XCTAssertEqual(title(after, ledger.firstMachine), "Lab")
            XCTAssertEqual(title(after, ledger.added), "Studio")
            XCTAssertEqual(title(after, local), "This Mac")
            XCTAssertEqual(after.rows.map(\.id), before.rows.map(\.id), "the same rows, keyed by the stored machine id")
            XCTAssertEqual(after.rows.map(\.totals), before.rows.map(\.totals))
            // The coverage notes name it the same way.
            let notes = UsageReportsPresentation.importedMachineNotes(for: model, importedMachineNames: renamed.displayNames)
            XCTAssertTrue(notes.contains { $0.hasPrefix("Lab: imported from its own usage ledger") }, "\(notes)")
            XCTAssertFalse(notes.contains { $0.contains("Other Mac") || $0.hasPrefix("Other machine") }, "\(notes)")
        }
    }

    /// The history document (the desktop Analytics chart and the web
    /// dashboard's `/api/usage-history` both read it) is cached by content
    /// key. The first machine's name is one of its inputs: a rename with an
    /// unchanged ledger rebuilds it once, and nothing rebuilds again until
    /// something changes.
    func testTheHistoryDocumentTakesTheRenameAfterItsCachedBuild() throws {
        try fixture { root in
            let ledger = try makeLedger(root)
            let history = root.appendingPathComponent(UsageHistoryDocument.fileName)
            final class Name: @unchecked Sendable { var value: String? = "Studio" }
            let name = Name()
            let lane = UsageHistoryPublication(ledgerURL: URL(fileURLWithPath: ledger.path), fileURL: history, sources: [source],
                                               localMachineID: local, firstMachineName: { name.value })
            func machineLabels(_ data: Data) throws -> [String] {
                let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                let machine = ((root["dimensions"] as? [String: Any])?["machine"] as? [String: Any])?["series"] as? [[String: Any]]
                return (machine ?? []).compactMap { $0["label"] as? String }.sorted()
            }
            XCTAssertTrue(lane.refresh(now: now))
            XCTAssertEqual(try machineLabels(Data(contentsOf: history)), ["Studio", "Studio", "This Mac"])
            XCTAssertEqual(lane.buildCount, 1)

            name.value = "Lab"
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(120)), "the rename alone republishes")
            XCTAssertEqual(lane.buildCount, 2, "rebuilt, not the cached bytes")
            let data = try Data(contentsOf: history)
            XCTAssertEqual(try machineLabels(data), ["Lab", "Studio", "This Mac"])
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(240)), "settled again for the same name")
            XCTAssertEqual(lane.buildCount, 2)

            // Both readers of the document see the new name.
            let web = try XCTUnwrap(DashboardReportDTO.project(data, kind: .history), "/api/usage-history serves it")
            XCTAssertEqual(try machineLabels(web), ["Lab", "Studio", "This Mac"])
            let desktop = try DesktopUsageAnalytics(data: data, localMachineName: nil)
            XCTAssertEqual((desktop.series[.machine] ?? []).map(\.label).sorted(), ["Lab", "Studio", "This Mac"])

            name.value = nil
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(360)))
            XCTAssertEqual(try machineLabels(Data(contentsOf: history)), ["Other machine", "Studio", "This Mac"],
                           "no known name: the neutral label, never 'Other Mac'")
        }
    }

    /// The app's rename handler: a rename forces one rebuild even while the
    /// ledger is busy (the plain timer path waits out the minute), and a
    /// document already written with the current name (the launch case: the
    /// name is set before the first build) is never rebuilt for it.
    func testARenameForcesOneRebuildAndTheCurrentNameNone() throws {
        try fixture { root in
            let ledger = try makeLedger(root)
            let history = root.appendingPathComponent(UsageHistoryDocument.fileName)
            final class Name: @unchecked Sendable { var value: String? = "Studio" }
            let name = Name()
            let lane = UsageHistoryPublication(ledgerURL: URL(fileURLWithPath: ledger.path), fileURL: history, sources: [source],
                                               localMachineID: local, firstMachineName: { name.value })
            lane.invalidateIfFirstMachineNameChanged()   // nothing written yet: the first build is due anyway
            XCTAssertTrue(lane.refresh(now: now))
            XCTAssertEqual(lane.buildCount, 1)
            lane.invalidateIfFirstMachineNameChanged()   // the document already shows "Studio"
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(1)))
            XCTAssertEqual(lane.buildCount, 1, "no rebuild for the name it already shows")

            name.value = "Lab"
            // One second after the last publication, the ledger not quiet:
            // without the forced refresh this waits for the timer.
            lane.invalidateIfFirstMachineNameChanged()
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(2)))
            XCTAssertEqual(lane.buildCount, 2)
            let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: history)) as? [String: Any])
            let series = ((document["dimensions"] as? [String: Any])?["machine"] as? [String: Any])?["series"] as? [[String: Any]] ?? []
            XCTAssertEqual(series.compactMap { $0["label"] as? String }.sorted(), ["Lab", "Studio", "This Mac"])
            lane.invalidateIfFirstMachineNameChanged()
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(3)))
            XCTAssertEqual(lane.buildCount, 2)
        }
    }

    // MARK: - The Mac app's wiring (source checks; the app does not build on Linux)

    private func appSource(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer").appendingPathComponent(path),
                          encoding: .utf8)
    }

    func testTheAppFeedsTheFirstMachinesLiveNameToReportsAndHistory() throws {
        // The source: the first machine's own name, as the CLI's Shared usage
        // line and Settings show it, reported on every change.
        let client = try appSource("Services/PeerStateClient.swift")
        XCTAssertTrue(client.contains("var knownName: String? {\n        PeerMachineName.sanitized(localName) ?? state?.reportedMachineLabel\n    }"))
        XCTAssertEqual(client.components(separatedBy: "onKnownNameChange?(knownName)").count - 1, 2,
                       "a rename and a snapshot (or reset) both report the name")
        let app = try appSource("App.swift")
        XCTAssertTrue(app.contains("peer.onKnownNameChange = { FirstMachineName.shared.update($0) }"))
        XCTAssertTrue(app.contains("FirstMachineName.shared.update(peer.knownName)"))
        let launchName = try XCTUnwrap(app.range(of: "FirstMachineName.shared.update(AppObjects.peer.knownName)"))
        let firstBuild = try XCTUnwrap(app.range(of: "usageHistory.publishAtStartup()"))
        XCTAssertLessThan(launchName.lowerBound, firstBuild.lowerBound, "the saved name is known before the first history build")
        XCTAssertFalse(try appSource("Services/PeerConnections.swift").contains("FirstMachineName"),
                       "added machines keep their own import label")
        // Round 2: each import says which connection delivered it, so the
        // first machine is found by its connection, never by its label.
        XCTAssertTrue(app.contains("await scanner?.importPeerUsage(body, source: UsageLedgerMachineImport.Source.first)"))
        XCTAssertTrue(try appSource("Services/PeerConnections.swift").contains(
            "return await scanner.importPeerUsage(body, machineLabel: usageLabel,\n                                             source: UsageLedgerMachineImport.Source.added(id))"))
        let scanner = try appSource("Services/SessionScanner.swift")
        XCTAssertTrue(scanner.contains("source: UsageLedgerMachineImport.Source?) async -> PeerUsageExchange.ImportReceipt {"),
                      "no default: a caller cannot forget its connection")
        XCTAssertTrue(scanner.contains("machineLabel: machineLabel,\n            source: source\n        )"), "passed on to the ledger lane")
        let ingestion = try appSource("Services/CLILedgerIngestionService.swift")
        XCTAssertTrue(ingestion.contains("source: UsageLedgerMachineImport.Source?\n    ) -> PeerUsageExchange.ImportReceipt {"))
        XCTAssertTrue(ingestion.contains("machineLabel: machineLabel,\n                source: source\n"))
        XCTAssertEqual(try ["App.swift", "Services/PeerConnections.swift"].map { try appSource($0).components(separatedBy: "importPeerUsage(").count - 1 },
                       [1, 1], "the two imports, each naming its connection")
        // Reports: named at publish time with the name as it is THEN, and
        // re-labelled on a rename without a read.
        let reports = try appSource("Services/UsageReportCoordinator.swift")
        XCTAssertTrue(reports.contains("forName: FirstMachineName.didChange"))
        XCTAssertTrue(reports.contains("""
            MainActor.assumeIsolated {
                            self?.firstMachineNameDidChange()
                            self?.republishForMachineNames()
                        }
            """), "a rename re-labels the open report and republishes the summary that names its machines (#241)")
        XCTAssertTrue(reports.contains("if !enrichment.machines.isNamed(for: current) {"), "publish re-checks the name")
        XCTAssertTrue(reports.contains("guard !enrichment.machines.isNamed(for: current) else { return }"))
        XCTAssertEqual(reports.components(separatedBy: "firstMachineName: firstMachineName").count - 1, 3,
                       "both enrichments of a read, and the Core names")
        XCTAssertTrue(reports.contains("let imported = UsageLedgerMachineImport.importedMachines(ledgerPath: ledgerPath)"),
                      "labels and connection markers in one read")
        XCTAssertFalse(reports.contains("importedMachineNames(ledgerPath:"), "never the labels alone")
        // History: the name is an input of the document's keys, and a rename
        // rebuilds once it settles.
        let history = try appSource("Services/UsageHistoryPublisher.swift")
        XCTAssertTrue(history.contains("firstMachineName: { FirstMachineName.shared.current })"))
        XCTAssertTrue(history.contains("forName: FirstMachineName.didChange"))
        XCTAssertTrue(history.contains("self.lane.asyncAfter(deadline: .now() + Self.renameSettle, execute: item)"))
        XCTAssertTrue(history.contains("publication.invalidateIfFirstMachineNameChanged()"))
    }
}
