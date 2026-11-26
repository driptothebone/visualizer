import Foundation
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class HermesHeaderCountTests: XCTestCase {
    private func fixture() throws -> [PeerSession] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try PeerState.decode(Data(contentsOf: root.appendingPathComponent("Fixtures/golden/hermes-header-counts.json"))).sessions
    }

    func testNineConversationsCountAsEightTopLevelRowsLocallyAndOnPeer() throws {
        let remote = try fixture()
        let local = remote.map(goldenNativeSession)
        XCTAssertEqual(local.filter(\.isAvailableForInput).count, 5, "reproduces the old five-ready header")
        XCTAssertEqual(local.filter(\.currentTaskIsActive).count, 4)
        let localPlan = HermesProfilePresentation.plan(local)
        let peerPlan = HermesProfilePresentation.plan(remote)
        XCTAssertEqual(localPlan.rows.count, 9, "no source conversations are discarded")
        XCTAssertEqual(localPlan.sections.count, 8, "the mixed profile folds two roots into one working row")
        XCTAssertEqual(localPlan.summaryRows.count, 8)
        XCTAssertEqual(peerPlan.summaryRows.count, 8)
        XCTAssertEqual(localPlan.summaryRows.filter(\.isAvailableForInput).count, 4)
        XCTAssertEqual(localPlan.summaryRows.filter(\.currentTaskIsActive).count, 4)
        XCTAssertEqual(peerPlan.summaryRows.filter { PeerRules.operationalAvailability($0) == .available }.count, 4)
        XCTAssertEqual(peerPlan.summaryRows.filter { PeerRules.operationalAvailability($0) == .working }.count, 4)
        XCTAssertEqual(localPlan.summaryRows.map(\.liveRosterStatus), peerPlan.summaryRows.map(\.status))
        XCTAssertEqual(localPlan.summaryRows.map(\.id), localPlan.sections.compactMap { ($0.aggregate ?? $0.rows.first)?.id })
        XCTAssertTrue(localPlan.summaryRows.contains { $0.operationalBadge == .availableWorkersWorking && $0.isAvailableForInput },
                      "a parent waiting on agents stays ready, not working")
    }

    func testUngroupedUnknownAndIndependentRootsKeepTheirOwnRows() throws {
        var rows = try fixture()
        // Older peers have no grouping metadata; a common label never merges them.
        rows = rows.map { row in
            PeerSession(id: row.id, provider: "hermes", displayName: "Same label", status: row.status,
                        operationalState: row.operationalState)
        }
        XCTAssertEqual(HermesProfilePresentation.plan(rows).summaryRows.count, 9)
        let unknown = PeerSession(id: "unknown", provider: "hermes", status: "unknown", operationalState: "unknown")
        let plan = HermesProfilePresentation.plan([unknown])
        XCTAssertEqual(plan.summaryRows.count, 1)
        XCTAssertEqual(PeerRules.operationalAvailability(plan.summaryRows[0]), .unavailable)
        XCTAssertTrue(HermesProfilePresentation.plan([PeerSession]()).summaryRows.isEmpty)
    }
}
