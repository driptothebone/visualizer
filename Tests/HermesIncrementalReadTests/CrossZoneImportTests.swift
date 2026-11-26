import Foundation
import XCTest
import SQLite3
@testable import ClaudeVisualizerCore

/// #257: a machine in another zone keeps its own day and week labels when
/// its usage is imported (live document and dropped folder alike).
final class CrossZoneImportTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let receiverZone = TimeZone(identifier: "America/New_York")!
    private let sourceInstallation = "fixture-utc-installation"

    private func inZone<T>(_ zone: TimeZone, _ body: () throws -> T) rethrows -> T {
        try AccountingCalendar.$isolatedConfiguration.withValue(.init(machineZone: zone), operation: body)
    }

    private func withDirectory(_ test: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("visualizer-cross-zone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try test(directory)
    }

    private func ms(_ time: String) throws -> Int64 {
        Int64(try XCTUnwrap(ISO8601DateFormatter().date(from: time)).timeIntervalSince1970 * 1000)
    }

    /// Source labels made in UTC. Sunday 2026-11-01 12:00Z and 22:30Z are
    /// Sunday in both zones; Monday 2026-11-02 02:30Z is still Sunday
    /// (2026-W44) in New York, so its day and its week differ there.
    private func sourceFacts() throws -> [UsageLedgerFact] {
        let instants = [try ms("2026-11-01T12:00:00Z"), try ms("2026-11-01T22:30:00Z"), try ms("2026-11-02T02:30:00Z")]
        let days = ["2026-11-01", "2026-11-01", "2026-11-02"]
        var facts = instants.enumerated().map { index, instant in
            UsageLedgerFact(installationID: sourceInstallation, measurementSource: OpenCodeLedgerMeasurementSource.messageUsage,
                            sourceEventID: "fixture-event-\(index)", sourceRevision: 0, harness: .opencode,
                            provider: "deepseek", model: "fixture-model", billingClass: .meteredAPI,
                            quality: .exactSourceRecorded, periodGrain: .day, dayKey: days[index],
                            counts: .init(totalTokens: Int64(index + 1)), money: [], sourceAtMs: instant, observedAtMs: instant)
        }
        let lane = CLILedgerLane.codexCLI
        facts.append(UsageLedgerFact(
            installationID: sourceInstallation, measurementSource: lane.legacyLane.measurementSource,
            sourceEventID: "fixture-week", sourceRevision: 0, harness: lane.harness, provider: lane.provider,
            model: "fixture-model", billingClass: .subscriptionIncluded, quality: .lowerBound, periodGrain: .week,
            weekKey: "2026-W45", counts: .init(totalTokens: 40), money: [],
            sourceAtMs: instants[2], observedAtMs: instants[2]))
        return facts
    }

    /// The (day, week, sourceAt) labels of `facts`, order-independent.
    private func labels(_ facts: [UsageLedgerFact]) -> [String] {
        facts.map { "\($0.dayKey ?? "-")|\($0.weekKey ?? "-")|\($0.sourceAtMs)" }.sorted()
    }

    /// A UTC ledger at `<root>/<name>/usage-ledger.db` holding `sourceFacts()`.
    private func makeSourceLedger(in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try inZone(utc) {
            let store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
            defer { store.close() }
            _ = try store.adoptLocalInstallation(proposedInstallationID: sourceInstallation,
                                                 machineID: "fixture-utc-machine", createdAtMs: 0)
            _ = try store.apply(facts: try sourceFacts(), cursor: nil)
            XCTAssertEqual(try store.metadataValue(forKey: UsageLedgerSchema.accountingZoneKey), utc.identifier)
        }
    }

    private func sourceDocument(_ folder: URL) throws -> PeerUsageExchange.Document {
        try inZone(utc) {
            let store = try UsageLedgerStore.openReadOnly(path: folder.appendingPathComponent("usage-ledger.db").path)
            defer { store.close() }
            return try PeerUsageExchange.document(store: store, machineName: nil, shareNames: false)
        }
    }

    private func receiver(_ root: URL, _ body: (UsageLedgerStore) throws -> Void) throws {
        try inZone(receiverZone) {
            let store = try UsageLedgerStore(path: root.appendingPathComponent("receiver.db").path)
            defer { store.close() }
            _ = try store.adoptLocalInstallation(proposedInstallationID: "fixture-receiver", machineID: "fixture-receiver-machine",
                                                 createdAtMs: 0)
            try body(store)
            XCTAssertEqual(AccountingCalendar.identifier, receiverZone.identifier, "importing never re-pins this Mac's calendar")
        }
    }

    private func documentBody(_ document: PeerUsageExchange.Document, zone: String?) throws -> Data {
        var copy = PeerUsageExchange.Document(installationID: document.installationID, machineID: document.machineID,
                                              machineName: document.machineName, ledgerSchema: document.ledgerSchema,
                                              facts: document.facts, accountingZone: zone)
        copy.selfHostedPrices = document.selfHostedPrices
        return try PeerUsageExchange.encode(copy)
    }

    // MARK: Live document

    func testPeerDocumentFromAnotherZoneKeepsEveryFactWithItsSourceLabels() throws {
        try withDirectory { root in
            let folder = root.appendingPathComponent("source", isDirectory: true)
            try makeSourceLedger(in: folder)
            let document = try sourceDocument(folder)
            XCTAssertEqual(document.accountingZone, utc.identifier)
            let body = try PeerUsageExchange.encode(document)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: PeerUsageExchange.inflate(body, limit: 1 << 24)) as? [String: Any])
            XCTAssertEqual(wire["accountingZone"] as? String, utc.identifier, "the sender names the zone its labels were made in")
            try receiver(root) { store in
                let decoded = try PeerUsageExchange.decode(body)
                XCTAssertEqual(decoded.skippedFacts, 0)
                XCTAssertEqual(decoded.accountingZone, utc.identifier)
                let result = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: "fixture-receiver-machine",
                                                              nowMs: try ms("2026-11-02T12:00:00Z"))
                XCTAssertEqual(result, .imported(factCount: 4, label: UsageLedgerMachineImport.liveDefaultLabel, skippedFacts: 0))
                let stored = try store.allFacts(installationID: decoded.installationID, limit: 100)
                XCTAssertEqual(labels(stored), labels(try sourceFacts()), "stored with the source's own labels, never re-keyed")
                // The same instant is a different day and week on this Mac.
                XCTAssertEqual(AccountingCalendar.dayKey(forMs: try ms("2026-11-02T02:30:00Z")), "2026-11-01")
                XCTAssertEqual(AccountingCalendar.weekKey(forMs: try ms("2026-11-02T02:30:00Z")), "2026-W44")
            }
        }
    }

    func testPeerDocumentWithoutAZoneIsCheckedInThisMacsZoneAndSaysWhatItSkipped() throws {
        try withDirectory { root in
            let folder = root.appendingPathComponent("source", isDirectory: true)
            try makeSourceLedger(in: folder)
            // As 1.5.37 and older send it: no zone in the header.
            let body = try documentBody(try sourceDocument(folder), zone: nil)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: PeerUsageExchange.inflate(body, limit: 1 << 24)) as? [String: Any])
            XCTAssertNil(wire["accountingZone"])
            try receiver(root) { store in
                let result = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: "fixture-receiver-machine",
                                                              nowMs: try ms("2026-11-02T12:00:00Z"))
                // The Sunday facts agree in both zones; the Monday day and the
                // W45 week contradict this Mac's calendar and are counted as skipped.
                XCTAssertEqual(result, .imported(factCount: 2, label: UsageLedgerMachineImport.liveDefaultLabel, skippedFacts: 2))
            }
        }
    }

    func testPeerDocumentWithAnUnknownZoneIsRefusedWhole() throws {
        try withDirectory { root in
            let folder = root.appendingPathComponent("source", isDirectory: true)
            try makeSourceLedger(in: folder)
            let document = try sourceDocument(folder)
            try receiver(root) { store in
                for zone in ["Fixture/Nowhere", ""] {
                    let body = try documentBody(document, zone: zone)
                    XCTAssertThrowsError(try PeerUsageExchange.decode(body)) { error in
                        XCTAssertEqual(error as? PeerUsageExchange.ExchangeError, .malformed("accounting_zone"))
                    }
                    let result = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: "fixture-receiver-machine",
                                                                  nowMs: try ms("2026-11-02T12:00:00Z"))
                    XCTAssertEqual(result, .refused("peer_accounting_zone_unknown"))
                }
                XCTAssertTrue(try store.allFacts(installationID: document.installationID, limit: 100).isEmpty)
                XCTAssertTrue(try store.allFacts(installationID: PeerUsageExchange.pseudonym("installation", document.installationID),
                                                 limit: 100).isEmpty, "nothing partial was written")
            }
        }
    }

    // MARK: Dropped folder

    func testDroppedFolderFromAnotherZoneKeepsEveryFactWithItsSourceLabels() throws {
        try withDirectory { root in
            let importRoot = root.appendingPathComponent("import", isDirectory: true)
            try makeSourceLedger(in: importRoot.appendingPathComponent("fixture-utc", isDirectory: true))
            try receiver(root) { store in
                let outcomes = UsageLedgerMachineImport.importDroppedFolders(
                    importRoot: importRoot, store: store, localArchiveRoot: nil,
                    localMachineID: "fixture-receiver-machine", nowMs: try ms("2026-11-02T12:00:00Z"))
                XCTAssertEqual(outcomes.map(\.result), [.imported(sequence: 1, factCount: 4)])
                let stored = try store.allFacts(installationID: sourceInstallation, limit: 100)
                XCTAssertEqual(labels(stored), labels(try sourceFacts()))
            }
        }
    }

    func testDroppedFolderWithAnUnknownZoneIsRefusedWithItsReason() throws {
        try withDirectory { root in
            let importRoot = root.appendingPathComponent("import", isDirectory: true)
            let folder = importRoot.appendingPathComponent("fixture-utc", isDirectory: true)
            try makeSourceLedger(in: folder)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("usage-ledger.db").path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "UPDATE ledger_metadata SET value='Fixture/Nowhere' WHERE key='accounting_zone'",
                                        nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            try receiver(root) { store in
                let outcomes = UsageLedgerMachineImport.importDroppedFolders(
                    importRoot: importRoot, store: store, localArchiveRoot: nil,
                    localMachineID: "fixture-receiver-machine", nowMs: try ms("2026-11-02T12:00:00Z"))
                XCTAssertEqual(outcomes.map(\.result), [.skipped("unreadable_ledger_accounting_zone")])
                XCTAssertTrue(try store.allFacts(installationID: sourceInstallation, limit: 100).isEmpty)
            }
        }
    }

    func testDroppedFolderWhoseFactContradictsItsOwnZoneFailsWholeWithItsReason() throws {
        try withDirectory { root in
            let importRoot = root.appendingPathComponent("import", isDirectory: true)
            let folder = importRoot.appendingPathComponent("fixture-utc", isDirectory: true)
            try makeSourceLedger(in: folder)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("usage-ledger.db").path, &db), SQLITE_OK)
            // A label that matches neither zone for its instant.
            XCTAssertEqual(sqlite3_exec(db, "UPDATE usage_fact SET day_key='2026-10-30' WHERE source_event_id='fixture-event-0'",
                                        nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            try receiver(root) { store in
                let outcomes = UsageLedgerMachineImport.importDroppedFolders(
                    importRoot: importRoot, store: store, localArchiveRoot: nil,
                    localMachineID: "fixture-receiver-machine", nowMs: try ms("2026-11-02T12:00:00Z"))
                XCTAssertEqual(outcomes.map(\.result), [.skipped("period_key_mismatch")])
                XCTAssertTrue(try store.allFacts(installationID: sourceInstallation, limit: 100).isEmpty)
            }
        }
    }
}
