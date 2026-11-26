import Foundation
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

func goldenNativeSession(_ row: PeerSession) -> ClaudeSession {
    var result = ClaudeSession(id: row.id, pid: 12345, cwd: "/fixture", startedAt: Date(timeIntervalSince1970: 0),
        usage: row.contextFraction.map { .init(inputTokens: 0, cacheCreationInputTokens: 0, cacheReadInputTokens: 0,
            outputTokens: 0, model: "fixture-model", contextWindowUsedOverride: Int($0 * 1000), contextWindowLimitOverride: 1000) },
        activeTime: 0, currentTaskStart: row.runTimerStart, currentTaskIsActive: PeerRules.operationalAvailability(row) == .working,
        hasPendingToolCall: false, totalTokensConsumed: 0, estimatedCostUSD: 0,
        weeklyTokensConsumed: 0, weeklyActiveTime: 0, weeklyCostUSD: 0,
        totalCacheCreation: 0, totalCacheRead: 0, totalInputTokens: 0, cacheVelocity: 0,
        hookBlockCount: 0, hookBlocks: [], isAlive: true, turns: [], subagents: [],
        toolCounts: [:], compactionCount: 0, contextVelocity: 0,
        longestTaskDuration: nil, jsonlLastModifiedAt: nil, jsonlFileAge: 0)
    result.subagents = (row.children ?? []).map { child in
        SubagentInfo(id: child.id, displayName: child.displayName ?? child.id, description: "", subagentType: "agent", model: child.model ?? "fixture-model",
            tokenCount: 0, estimatedCostUSD: 0, isActive: child.isWorking, startDate: child.runTimerStart, lastActiveDate: nil, didComplete: child.status == "dead")
    }
    result.provider = .hermes
    result.displayNameOverride = row.name
    result.hermesConversation = row.hermesConversation
    result.lastEntryDate = row.timestamps?.lastActiveAt
    result.sourceObservedAt = row.timestamps?.sourceObservedAt
    return result
}

/// Reassemble the named view of a real exporter generation without reading Blob World.
func namedExport(from sharedState: URL) throws -> Data {
    let bytes = try Data(contentsOf: sharedState)
    let companion = sharedState.deletingLastPathComponent().appendingPathComponent(T3DashboardTitles.fileName)
    let titles = try JSONDecoder().decode(T3DashboardTitles.self, from: Data(contentsOf: companion))
    return try XCTUnwrap(titles.applying(to: bytes), "the published companion must match this state generation")
}

final class LiveSnapshotGoldenTests: XCTestCase {
    func testSharedSnapshotBeforeTransportCapAndStableProfileOrder() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Fixtures/golden/live-sessions.json"))) as? [String: Any])
        let state = try PeerState.decode(JSONSerialization.data(withJSONObject: json["state"]!))
        let expected = json["expected"] as! [String: Any]
        let rows = state.sessions.map(\.liveSnapshot)
        let snapshot = LiveSessionSnapshot(rows: rows, transportCap: json["transportCap"] as! Int)
        XCTAssertEqual(snapshot.orderedRows.map(\.id), expected["order"] as! [String])
        XCTAssertEqual(snapshot.transportedRows.count, 3)
        XCTAssertEqual(snapshot.counts.total, 6)
        XCTAssertEqual(snapshot.counts.active, 2)
        XCTAssertEqual(snapshot.counts.available, 4)
        for row in rows { XCTAssertEqual(row.status, (expected["status"] as! [String: String])[row.id]) }
        let changed = rows.map { row in
            var copy = row; copy.contextFraction = 1; copy.lastActivityAt = Date(); return copy
        }
        XCTAssertEqual(LiveSessionSnapshot(rows: changed).orderedRows.map(\.id), snapshot.orderedRows.map(\.id))
        XCTAssertEqual(HermesProfilePresentation.plan(state.sessions).sections.flatMap { $0.rows.map(\.id) }, expected["order"] as! [String])
    }
    @MainActor
    func testActualNativeExporterAndPeerUseIdenticalGoldenFacts() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Fixtures/golden/live-sessions.json"))) as? [String: Any])
        let peer = try PeerState.decode(JSONSerialization.data(withJSONObject: json["state"]!))
        let local = peer.sessions.map(goldenNativeSession)
        let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("snapshot-wire-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent("state.json")
        ExternalStateExporter(outputURL: output, blobWorldOutputURL: scratch.appendingPathComponent("blob.json")).export(
            claudeSessions: [], codexSessions: [], hermesSessions: local, claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0), codexWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0))
        let exported = try PeerState.decode(namedExport(from: output))
        let nativePlan = HermesProfilePresentation.plan(local)
        XCTAssertEqual(exported.sessions.map(\.id), nativePlan.rows.map(\.id))
        for native in local {
            let wire = try XCTUnwrap(exported.sessions.first { $0.id == native.id })
            XCTAssertEqual(wire.liveSnapshot, native.liveSnapshot)
        }
        let peerPlan = HermesProfilePresentation.plan(exported.sessions)
        XCTAssertEqual(peerPlan.sections.map(\.heading?.title), nativePlan.sections.map(\.heading?.title))
        for (remote, local) in zip(peerPlan.sections, nativePlan.sections) {
            XCTAssertEqual(remote.aggregate?.status, local.aggregate?.liveRosterStatus)
            XCTAssertEqual(remote.aggregate?.contextFraction, local.aggregate?.liveSnapshot.contextFraction)
            XCTAssertEqual(remote.aggregate?.timestamps?.lastActiveAt, local.aggregate?.liveSnapshot.lastActivityAt)
        }
    }

}
