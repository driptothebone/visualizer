import Foundation
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class HermesConversationMaterializationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_100)

    private func records(continued: Bool = false) throws -> [HermesSessionRules.SessionRecord] {
        var rows: [[String: Any]] = (1...3).map { index in
            ["id": "root-\(index)", "source": "telegram", "title": "Same title",
             "startedAt": 1_790_000_000.0, "lastActivityAt": 1_790_000_090.0,
             "activityDescription": index == 2 ? "executing tool: Read" : "",
             "contextWindowUsed": index * 1000, "model": "fixture-model-\(index)",
             "inputTokens": index * 100, "outputTokens": index * 10, "apiCallCount": 1]
        }
        rows.append(["id": "child-b", "source": "subagent", "parentSessionID": "root-2",
                     "startedAt": 1_790_000_040.0, "endedAt": 1_790_000_080.0, "model": "fixture-child"])
        if continued {
            rows.append(["id": "continued-a", "source": "telegram", "parentSessionID": "root-1",
                         "title": "Renamed continuation", "startedAt": 1_790_000_050.0,
                         "lastActivityAt": 1_790_000_099.0, "contextWindowUsed": 5000, "model": "fixture-new-model"])
        }
        return try XCTUnwrap(HermesSessionRules.decodeSQLiteSessionRows(
            JSONSerialization.data(withJSONObject: rows), fallbackProfileName: "fixture-profile"))
    }

    private func snapshots(_ records: [HermesSessionRules.SessionRecord]) -> [HermesProviderScanService.Snapshot] {
        let settings = HermesProviderScanService.ProfileSettings(
            model: "fixture-default", provider: "fixture-provider", effort: nil, fallbackActive: false,
            contextWindowLimit: 8192, maxOutputTokens: nil, compressionRatio: nil,
            codexGPTRouteAutoraise: false, compressionModelThresholds: [:], compressionTokenCap: nil)
        return HermesSessionRules.profileRows(profileName: "fixture-profile", gatewayRunning: true,
            sessions: records, now: now, trackedProfiles: ["fixture-profile"]).map {
            .init(row: $0, profileName: "fixture-profile", settings: settings, records: records,
                  hasAuthoritativeUsageTelemetry: true, hasAuthoritativeOperationalStatus: true,
                  sourceObservedAt: now, evaluatedAt: now, ledgerSweep: nil)
        }
    }

    @MainActor
    func testCompactWorkingRootWithoutTimelineNeverSaysIdle() throws {
        let sessions = HermesProviderScanService.materialize(snapshots(try records()), machineID: "fixture-machine")
        let working = try XCTUnwrap(sessions.first { $0.hasActiveWork })
        XCTAssertNil(working.currentTaskStart)
        XCTAssertFalse(CompactSessionRowView(session: working).showsIdleActivity,
                       "a missing duration is unavailable, not evidence that active work is idle")
        let available = try XCTUnwrap(sessions.first { !$0.hasActiveWork && $0.isAlive })
        XCTAssertTrue(CompactSessionRowView(session: available).showsIdleActivity)
    }

    @MainActor
    func testCompactHermesProfileOnlyAndConcurrentOrdinals() throws {
        let rows = HermesProviderScanService.materialize(snapshots(try records()), machineID: "fixture-machine")
        let title = try XCTUnwrap(rows.first?.hermesConversation?.profileLabel)
        let originalIDs = rows.map(\.id)
        let labels = rows.map { HermesProfilePresentation.compactLabel(for: $0, in: rows) }
        XCTAssertEqual(Set(labels), Set([title + " 1", title + " 2", title + " 3"]))
        XCTAssertTrue(labels.allSatisfy { !$0.contains("·") && !$0.contains("Same title") })
        for session in rows {
            XCTAssertEqual(HermesProfilePresentation.compactLabel(for: session, in: [session]), session.displayName,
                           "filtering to one concurrent session must retain the sender-assigned number")
            XCTAssertEqual(CompactSessionRowView(session: session, concurrentSessions: rows).compactDisplayName,
                           HermesProfilePresentation.compactLabel(for: session, in: rows))
        }
        XCTAssertEqual(rows.map(\.id), originalIDs, "presentation must not mutate identity")
        XCTAssertTrue(rows.allSatisfy { $0.hermesConversation?.title == "Same title" })
        let singleRecords = Array(try records().prefix(1))
        XCTAssertEqual(HermesProviderScanService.materialize(snapshots(singleRecords), machineID: "fixture-machine").first?.displayName, title)
    }

    @MainActor
    func testActualMaterializerKeepsIDsContextAndOwnershipIsolated() throws {
        let input = snapshots(try records())
        let week = HermesWeeklyLedger.ProfileWeek(displayName: "Fixture", tokens: 9999, estimatedCostUSD: 12)
        let actual = HermesProviderScanService.materialize(input, weeklyByProfile: ["fixture-profile": week], machineID: "fixture-machine")
        XCTAssertEqual(actual.count, 3)
        XCTAssertEqual(Set(actual.map(\.id)).count, 3)
        XCTAssertEqual(Set(actual.compactMap { $0.usage?.contextWindowUsed }), [1000,2000,3000])
        XCTAssertEqual(actual.filter { !$0.subagents.isEmpty }.count, 1)
        XCTAssertEqual(actual.first { !$0.subagents.isEmpty }?.resolvedModel, "fixture-model-2")
        XCTAssertTrue(actual.allSatisfy { !$0.hasAuthoritativeWeeklyTelemetry && $0.weeklyTokensConsumed == 0 },
                      "profile aggregates are not duplicated into individual root facts")
        XCTAssertTrue(actual.allSatisfy { $0.hermesProfileName == "fixture-profile" })
        let next = HermesProviderScanService.materialize(snapshots(try records(continued: true)), machineID: "fixture-machine")
        XCTAssertEqual(Set(actual.map(\.id)), Set(next.map(\.id)), "continuation/rename cannot replace presentation identity")
        XCTAssertTrue(next.contains { $0.resolvedModel == "fixture-new-model" && $0.usage?.contextWindowUsed == 5000 })
        let elsewhere = HermesProviderScanService.materialize(input, machineID: "other-fixture-machine")
        XCTAssertTrue(Set(actual.map(\.id)).isDisjoint(with: elsewhere.map(\.id)))
    }

    @MainActor
    func testAccountingSamplesAProfileOnceButAnyRootCanBeActive() throws {
        let source = try records()
        let inputs = HermesProviderScanService.weeklyLedgerInputs(snapshots(source))
        XCTAssertEqual(inputs.observations.count, source.count)
        XCTAssertEqual(Set(inputs.observations.map(\.sessionID)).count, source.count)
        XCTAssertEqual(inputs.activeProfiles, ["fixture-profile"], "the first idle root cannot hide a later working root")
        let single = HermesProviderScanService.weeklyLedgerInputs(Array(snapshots(source).prefix(1)))
        let weekStart = WeeklyCalendar.mondayWeekStart(containing: now)
        var many = HermesWeeklyLedger(weekStart: weekStart)
        var one = HermesWeeklyLedger(weekStart: weekStart)
        many.fold(observations: inputs.observations, activeProfiles: [], now: now)
        one.fold(observations: single.observations, activeProfiles: [], now: now)
        XCTAssertEqual(many, one, "display fan-out cannot change accounting buckets or source-record baselines")
    }

    @MainActor
    func testGroupBoundaryExcludesNextUnrelatedProfile() throws {
        let rows = HermesProviderScanService.materialize(snapshots(try records()), machineID: "fixture-machine")
        var epsilon = rows[2]
        epsilon.hermesConversation = .make(machineID: "fixture-machine", profileName: "epsilon", profileLabel: "Epsilon", kind: .conversation)
        let plan = HermesProfilePresentation.plan([rows[0], epsilon, rows[1]])
        XCTAssertEqual(plan.sections.count, 2)
        XCTAssertEqual(plan.sections[0].rows.map(\.id), [rows[0].id, rows[1].id])
        XCTAssertEqual(plan.sections[0].heading?.count, 2)
        XCTAssertEqual(plan.sections[1].rows.map(\.id), [epsilon.id])
        XCTAssertNil(plan.sections[1].heading)
    }

    @MainActor
    func testProvenContinuationScopeIncludesNestedAgentsButNotSiblingHistory() throws {
        let raw: [[String: Any]] = [
            ["id": "root", "source": "telegram", "inputTokens": 1],
            ["id": "continued", "source": "telegram", "parentSessionID": "root", "inputTokens": 2],
            ["id": "a", "source": "subagent", "parentSessionID": "root", "inputTokens": 3],
            ["id": "b", "source": "subagent", "parentSessionID": "continued", "inputTokens": 4],
            ["id": "nested", "source": "subagent", "parentSessionID": "a", "inputTokens": 5],
            ["id": "other", "source": "cli", "inputTokens": 999],
            ["id": "other-agent", "source": "subagent", "parentSessionID": "other", "inputTokens": 999],
            ["id": "unresolved", "source": "telegram", "parentSessionID": "missing", "inputTokens": 6],
            ["id": "proved-child", "source": "subagent", "parentSessionID": "unresolved", "inputTokens": 7]
        ].enumerated().map { index, raw in
            var row = raw
            row["startedAt"] = now.timeIntervalSince1970 - 100 + Double(index)
            row["lastActivityAt"] = now.timeIntervalSince1970 - 1
            return row
        }
        let input = try XCTUnwrap(HermesSessionRules.decodeSQLiteSessionRows(JSONSerialization.data(withJSONObject: raw), fallbackProfileName: "fixture-profile"))
        XCTAssertEqual(Set(HermesSessionRules.conversationRecords(selectedSessionID: "continued", sessions: input).map(\.id)), ["root", "continued", "a", "b", "nested"])
        XCTAssertEqual(Set(HermesSessionRules.conversationRecords(selectedSessionID: "unresolved", sessions: input).map(\.id)), ["unresolved", "proved-child"])
        let actual = HermesProviderScanService.materialize(snapshots(input), machineID: "fixture-machine")
        let continued = try XCTUnwrap(actual.first { $0.totalInputTokens == 15 })
        XCTAssertEqual(continued.subagents.map(\.id), ["nested", "b", "a"])
        XCTAssertEqual(DetailSessionRowView(session: continued, navigation: NavigationState()).visibleAgents.count, 3)
    }

    @MainActor
    func testNativeGroupingUsesOnlyExplicitProfileMetadata() throws {
        let actual = HermesProviderScanService.materialize(snapshots(try records()), machineID: "fixture-machine")
        let grouped = HermesProfilePresentation.ordered(actual)
        XCTAssertEqual(Set(grouped.map(\.id)), Set(actual.map(\.id)))
        let headings = grouped.compactMap { HermesProfilePresentation.heading(for: $0, in: grouped) }
        XCTAssertEqual(headings.count, 1)
        XCTAssertEqual(headings.first?.title, "Fixture-profile")
        XCTAssertEqual(headings.first?.count, 3)
        let single = Array(grouped.prefix(1))
        XCTAssertNil(HermesProfilePresentation.heading(for: single[0], in: single), "single-root profile adds no heading")
        var unscoped = grouped
        for index in unscoped.indices {
            unscoped[index].hermesProfileName = nil
            unscoped[index].hermesConversation = nil
        }
        XCTAssertTrue(unscoped.allSatisfy { HermesProfilePresentation.heading(for: $0, in: unscoped) == nil },
                      "titles, identical CWD and opaque IDs cannot invent a profile grouping")
    }

    @MainActor
    func testUnresolvedAndPlaceholderMetadataCannotInflateConversationCounts() throws {
        let brokenData = try JSONSerialization.data(withJSONObject: [["id": "orphan", "source": "telegram",
            "parentSessionID": "missing-ancestor", "inputTokens": 1, "startedAt": 1_790_000_020.0]])
        let broken = try XCTUnwrap(HermesSessionRules.decodeSQLiteSessionRows(brokenData, fallbackProfileName: "fixture-profile"))
        let actual = HermesProviderScanService.materialize(snapshots(try records() + broken), machineID: "fixture-machine")
        XCTAssertEqual(actual.filter { $0.hermesConversation?.kind == .unresolved }.count, 0)
        let plan = HermesProfilePresentation.plan(actual)
        XCTAssertEqual(plan.headings.count, 1)
        XCTAssertEqual(plan.headings.values.first?.count, 4)
        XCTAssertEqual(plan.headings.values.first?.unresolvedCount, 0)
        let idle = HermesProviderScanService.materialize(snapshots([]), machineID: "fixture-machine")
        XCTAssertTrue(idle.isEmpty, "no live conversation means no materialized profile row")
        XCTAssertTrue(HermesProfilePresentation.plan(idle).headings.isEmpty)
    }

    @MainActor
    func testExpiredSourceCannotKeepAnyIndependentRootWorking() throws {
        let retained = snapshots(try records()).map {
            $0.reappraised(at: now.addingTimeInterval(1000), hasAuthoritativeOperationalStatus: false)
        }
        let actual = HermesProviderScanService.materialize(retained, machineID: "fixture-machine")
        XCTAssertEqual(actual.count, 3)
        XCTAssertTrue(actual.allSatisfy { !$0.currentTaskIsActive && !$0.hasActiveWork && !$0.hasPendingToolCall && !$0.isAlive },
                      "expired cached tool labels must not resurrect any root's active state")
        XCTAssertTrue(actual.allSatisfy { $0.sourceObservedAt == now }, "retention cannot advance the source observation clock")
    }

    @MainActor
    func testRealExporterAndPeerDecoderPreserveDistinctRootsAndOneAggregate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-conversation-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("state.json")
        let blob = folder.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: output, blobWorldOutputURL: blob)
        let actual = HermesProviderScanService.materialize(snapshots(try records()), machineID: "fixture-machine")
        exporter.export(claudeSessions: [], codexSessions: [], hermesSessions: actual,
                        claudeRateLimits: nil, codexRateLimits: nil,
                        claudeWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0),
                        codexWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0),
                        hermesWeekly: .init(tokens: 9999,costUSD: 12,activeSeconds: 100))
        let data = try Data(contentsOf: output)
        XCTAssertEqual(try namedExport(from: output), try Data(contentsOf: blob),
                       "Blob World consumes the same roots with local names restored")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let raw = try XCTUnwrap(json["sessions"] as? [[String: Any]])
        let groups = raw.compactMap { $0["hermesConversation"] as? [String: Any] }
        XCTAssertEqual(groups.count, 3, "each root exports its explicit profile scope")
        XCTAssertEqual(Set(groups.compactMap { $0["profileID"] as? String }).count, 1,
                       "three distinct roots belong to one opaque profile group")
        XCTAssertTrue(groups.allSatisfy { ($0["profileID"] as? String)?.hasPrefix("hermes-profile-") == true })
        XCTAssertEqual(Set(groups.compactMap { $0["kind"] as? String }), ["conversation"])
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let peers = try raw.map { try decoder.decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: $0)) }
        XCTAssertEqual(Set(peers.map(\.id)), Set(actual.map(\.id)))
        XCTAssertTrue(peers.allSatisfy { $0.hermesConversation != nil })
        let peerPlan = HermesProfilePresentation.plan(peers)
        XCTAssertEqual(peerPlan.headings.count, 1)
        XCTAssertEqual(peerPlan.headings.values.first?.count, 3)
        XCTAssertEqual(peerPlan.headings.values.first?.unresolvedCount, 0)
        XCTAssertEqual(Set(peerPlan.rows.map(\.id)), Set(actual.map(\.id)))
        XCTAssertEqual(PeerRules.visibleSessions(peers).count, 3)
        XCTAssertEqual(Set(peers.compactMap(\.contextUsed)), [1000,2000,3000])
        XCTAssertEqual(peers.filter { !($0.children ?? []).isEmpty }.count, 1)
        XCTAssertTrue(peers.allSatisfy { $0.tokens?.weekly == nil })
        let weekly = try XCTUnwrap(json["weekly"] as? [String: [String: Any]])
        XCTAssertEqual(weekly["hermes"]?["tokens"] as? Int, 9999)
    }
}
