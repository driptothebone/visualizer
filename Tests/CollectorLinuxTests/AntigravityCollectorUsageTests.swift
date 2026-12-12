@testable import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// Collector → published wire → Mac import → Analytics, using a synthetic
/// home only. No session reader, sign-in, socket or tool process is needed.
final class AntigravityCollectorUsageTests: XCTestCase {
    private func call(at date: Date) -> String {
        func varint(_ n: Int) -> [UInt8] {
            n < 128 ? [UInt8(n)] : [UInt8(n & 127) | 128] + varint(n >> 7)
        }
        func bytes(_ field: Int, _ data: [UInt8]) -> [UInt8] {
            varint(field * 8 + 2) + varint(data.count) + data
        }
        // Generation with 100 input, 20 output and a response identifier.
        let usage = [UInt8(16), 100, 24, 20] + bytes(11, Array("private-response-id".utf8))
        let time = bytes(9, bytes(4, [8] + varint(Int(date.timeIntervalSince1970))))
        let generation = bytes(1, bytes(4, usage) + time + bytes(19, Array("gemini-4-neon".utf8)))
        return "X'" + generation.map { String(format: "%02x", $0) }.joined() + "'"
    }

    func testCollectorPublishesCallsOnceAndTheMacImportsBothOrigins() throws {
        let f = try UsageFixtureHome()
        defer { f.remove() }
        let cli = f.home.appendingPathComponent(".gemini/antigravity-cli/conversations")
        let t3 = f.home.appendingPathComponent(".t3/userdata/providers/antigravity/" +
            String(repeating: "b", count: 64) + "/antigravity-acp/conversations")
        let today = UUID().uuidString, yesterday = UUID().uuidString
        for (dir, uuid, offset) in [(t3, today, -3600), (cli, today, -3600), (cli, yesterday, -26 * 3600)] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FixtureDatabases.create(dir.appendingPathComponent(uuid + ".db"), wal: true, [
                "CREATE TABLE trajectory_meta(trajectory_id TEXT, cascade_id TEXT)",
                "INSERT INTO trajectory_meta VALUES ('\(uuid)', '\(uuid)')",
                "CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB)",
                "INSERT INTO gen_metadata VALUES(0, \(call(at: f.now.addingTimeInterval(Double(offset)))))",
                "CREATE TABLE steps(idx INTEGER PRIMARY KEY, metadata BLOB, step_payload TEXT)",
                "INSERT INTO steps VALUES(0,NULL,'private-payload')"
            ])
        }
        let before = FixtureDatabases.folderStamps(cli)
        let collector = CollectorUsageLedger(.init(dataDirectory: f.dataDirectory, environment: f.environment,
            homeURL: f.home, machineID: CollectorUsageLedgerTests.machineID,
            proposedInstallationID: CollectorUsageLedgerTests.installationID))
        let outcome = collector.runRound(now: f.now)
        XCTAssertNil(outcome.ledgerFailure)
        XCTAssertNil(outcome.historyFailure)
        XCTAssertEqual(outcome.antigravityUnreadableFiles, 0)
        XCTAssertTrue(outcome.committed)
        let body = try Data(contentsOf: collector.usageFactsURL)
        let decoded = try PeerUsageExchange.decode(body)
        XCTAssertEqual(decoded.ledgerSchema, 4)
        XCTAssertEqual(decoded.skippedFacts, 0)
        XCTAssertEqual(decoded.facts.count, 2)
        XCTAssertEqual(Set(decoded.facts.map(\.measurementSource)), Set(AntigravityRoots.measurementSources))
        XCTAssertTrue(decoded.facts.allSatisfy {
            $0.harness == .antigravity && $0.model == "gemini-4-neon" && $0.billingClass == .unknown &&
            $0.money.map(\.kind) == [.subscriptionAPIEquivalent] && $0.money.first?.amount.value == 600
        })
        let payload = String(decoding: try PeerUsageExchange.inflateForTesting(body, limit: 1 << 20), as: UTF8.self)
        for privateValue in [today, yesterday, "private-response-id", "private-payload", f.home.path] {
            XCTAssertFalse(payload.lowercased().contains(privateValue.lowercased()))
        }
        XCTAssertFalse(collector.runRound(now: f.now.addingTimeInterval(120)).committed)
        XCTAssertEqual(try Data(contentsOf: collector.usageFactsURL), body)
        XCTAssertEqual(FixtureDatabases.folderStamps(cli), before)

        let target = f.root.appendingPathComponent("peer.db")
        let peer = try UsageLedgerStore(path: target.path)
        _ = try peer.adoptLocalInstallation(proposedInstallationID: "peer", machineID: "mac", createdAtMs: 0)
        try peer.registerInstallation(installationID: "peer", machineID: "mac", createdAtMs: 0)
        let folderPlan = try UsageLedgerMachineImport.plan(folder: f.dataDirectory, store: peer, localArchiveRoot: nil,
                                                           localMachineID: "mac", nowMs: 1)
        XCTAssertEqual(folderPlan.facts.count, 2)
        XCTAssertTrue(folderPlan.facts.allSatisfy { $0.billingClass == .unknown && $0.quality == .reconstructed })
        let label = UsageLedgerMachineImport.liveDefaultLabel
        XCTAssertEqual(PeerUsageExchange.importDocument(body: body, store: peer, localMachineID: "mac", nowMs: 2),
                       .imported(factCount: 2, label: label))
        XCTAssertEqual(PeerUsageExchange.importDocument(body: body, store: peer, localMachineID: "mac", nowMs: 3),
                       .unchanged(label: label))
        XCTAssertTrue(try PeerUsageExchange.document(store: peer, machineName: nil, shareNames: false).facts.isEmpty)
        peer.close()
        let publication = f.root.appendingPathComponent("published.json")
        let publisher = UsageHistoryPublication(ledgerURL: target, fileURL: publication, localMachineID: "mac", settings: { Data() })
        XCTAssertTrue(publisher.refresh(now: f.now), publisher.lastFailure ?? "no publication")
        for file in [publication, f.dataDirectory.appendingPathComponent(UsageHistoryDocument.fileName)] {
            let analytics = try DesktopUsageAnalytics(data: Data(contentsOf: file))
            let current = analytics.present(.init(range: .today, metric: .tokens, dimension: .tool), now: f.now)
            let prior = analytics.present(.init(range: .yesterday, metric: .tokens, dimension: .tool), now: f.now)
            XCTAssertEqual(current.stacks.filter { $0.total > 0 }.map(\.bucket.label), ["11:00"])
            XCTAssertEqual(prior.stacks.filter { $0.total > 0 }.map(\.bucket.label), ["10:00"])
            for day in [current, prior] {
                XCTAssertEqual(day.stacks.flatMap(\.segments).map(\.key), ["antigravity"])
                XCTAssertEqual(day.stacks.map(\.total).reduce(0, +), 120)
            }
        }
    }
}
