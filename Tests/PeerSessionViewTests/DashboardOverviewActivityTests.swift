import AppKit
import SwiftUI
import WebKit
import XCTest
import ClaudeVisualizerCore
import TicToolsTheme
@testable import ClaudeVisualizer

final class DashboardOverviewActivityTests: XCTestCase {
    private func local(_ id: String = "fixture-local", working: Bool = true) -> ClaudeSession {
        ClaudeSession(id: id, pid: 12345, cwd: "/fixture", startedAt: Date(),
            usage: nil, activeTime: 0, currentTaskStart: nil, currentTaskIsActive: working,
            hasPendingToolCall: false, totalTokensConsumed: 0, estimatedCostUSD: 0,
            weeklyTokensConsumed: 0, weeklyActiveTime: 0, weeklyCostUSD: 0,
            totalCacheCreation: 0, totalCacheRead: 0, totalInputTokens: 0, cacheVelocity: 0,
            hookBlockCount: 0, hookBlocks: [], isAlive: true, turns: [], subagents: [],
            toolCounts: [:], compactionCount: 0, contextVelocity: 0,
            longestTaskDuration: nil, jsonlLastModifiedAt: nil, jsonlFileAge: 0)
    }

    private func plan(_ peers: [PeerSession], local: [ClaudeSession] = []) -> DashboardOverviewActivity {
        DashboardOverviewActivity(local: local, visiblePeerSessions: peers,
                                  peerIdentity: "fixture-peer", peerLabel: "Fixture Mac")
    }

    @MainActor
    func testConversationCountsExcludeRunningChildrenOnSenderAndReceiver() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("conversation-counts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var roots = (0..<6).map { local("root-\($0)", working: $0 < 2) }
        roots[2].subagents = (0..<2).map { SubagentInfo(id: "child-\($0)", displayName: "Fixture helper", description: "",
            subagentType: "agent", model: "fixture", tokenCount: 0, estimatedCostUSD: 0,
            isActive: true, startDate: nil, lastActiveDate: nil, didComplete: false) }
        let output = folder.appendingPathComponent("state.json")
        ExternalStateExporter(outputURL: output, blobWorldOutputURL: folder.appendingPathComponent("blob.json")).export(
            claudeSessions: roots, codexSessions: [], claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0),
            codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let bytes = try Data(contentsOf: output)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let expected = ["total": 6, "active": 2, "available": 4, "dead": 0]
        XCTAssertEqual(json["counts"] as? [String: Int], expected)
        XCTAssertEqual((json["providerCounts"] as? [String: [String: Int]])?["claude"], expected)
        let peer = try PeerState.decode(NetworkStateProjection.encode(bytes))
        let received = PeerRules.visibleSessions(peer.sessions)
        XCTAssertEqual(received.count, 6)
        XCTAssertEqual(received.filter { PeerRules.operationalAvailability($0) == .working }.count, 2)
        XCTAssertEqual(received.filter { PeerRules.operationalAvailability($0) == .available }.count, 4)
        XCTAssertEqual(ExternalStateRules.counts(for: received.map { $0.status ?? "" }).total, 6)
        // These are the root-only inputs used by both native header summaries.
        XCTAssertEqual(roots.filter(\.isAvailableForInput).count, 4)
        XCTAssertEqual(roots.filter(\.currentTaskIsActive).count, 2)
        XCTAssertEqual(plan(received).activeAgentCount, 2, "agent accounting stays separate")
        XCTAssertEqual(plan([], local: roots).activeAgentCount, 2)
    }

    @MainActor
    func testNativeBlobLoadingIndicatorFollowsNavigationAndReload() {
        let webView = BlobWorldView.MotionResumingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let indicator = NSView()
        webView.installLoadingIndicator(indicator)
        let coordinator = BlobWorldView.Coordinator()
        coordinator.attach(to: webView)
        let url = URL(string: "http://127.0.0.1:7777/?compact=1")!
        coordinator.recordLoad(url: url, reloadToken: 0)
        XCTAssertFalse(indicator.isHidden)
        coordinator.webView(webView, didFinish: nil)
        XCTAssertTrue(indicator.isHidden)
        coordinator.recordLoad(url: url, reloadToken: 1)
        XCTAssertFalse(indicator.isHidden, "each explicit reload shows loading again")
        coordinator.webView(webView, didFinish: nil)
        XCTAssertTrue(indicator.isHidden)
    }

    func testLocalOneAndPeerFiveShareOneCappedEntryPlan() {
        let peers = (1...5).map { PeerSession(id: "peer-\($0)", operationalState: "working", children: []) }
        let activity = plan(peers, local: [local()])
        XCTAssertEqual(activity.tasks.count, 6)
        XCTAssertEqual(activity.taskRows.count, DashboardOverviewActivity.panelRowCap)
        XCTAssertEqual(activity.tasks.count - activity.taskRows.count, 1)
        XCTAssertEqual(Set(activity.entries.map(\.id)).count, 6)
        XCTAssertEqual(activity.activeAgentCount, 0, "Roots are tasks, not child agents")
        XCTAssertTrue(activity.hasReportedAgentCoverage)
    }

    func testPeerOnlyAndSameRawIDRemainSeparateFromLocalMachine() {
        let peer = PeerSession(id: "same", operationalState: "working")
        XCTAssertEqual(plan([peer]).tasks.count, 1)
        let activity = plan([peer], local: [local("same")])
        XCTAssertEqual(activity.tasks.count, 2)
        XCTAssertNotEqual(activity.tasks[0].id, activity.tasks[1].id)
        XCTAssertNil(activity.tasks[0].machineLabel)
        XCTAssertEqual(activity.tasks[1].machineLabel, "Fixture Mac")
    }

    func testSameProfileIndependentRootsAreNotCollapsed() throws {
        let metadata = try XCTUnwrap(HermesConversationMetadata.make(machineID: "fixture", profileName: "profile",
            profileLabel: "Fixture profile", kind: .conversation))
        let idA = "hermes-conversation-" + String(repeating: "a", count: 64)
        let idB = "hermes-conversation-" + String(repeating: "b", count: 64)
        var first = PeerSession(id: idA, provider: "hermes", displayName: "Same title", operationalState: "working")
        var second = PeerSession(id: idB, provider: "hermes", displayName: "Same title", operationalState: "working")
        first.hermesConversation = metadata
        second.hermesConversation = metadata
        let remote = plan([first, second])
        XCTAssertEqual(remote.tasks.count, 2)
        XCTAssertEqual(Set(remote.tasks.map(\.name)).count, 2)
        var localA = local(idA), localB = local(idB)
        localA.displayNameOverride = "Same title"
        localB.displayNameOverride = "Same title"
        localA.hermesConversation = metadata
        localB.hermesConversation = metadata
        let native = plan([], local: [localA, localB])
        XCTAssertEqual(Set(native.tasks.map(\.name)).count, 2)
        XCTAssertEqual(native.tasks.map { $0.localSession?.displayName }, native.tasks.map { Optional($0.name) },
            "Existing local renderers must receive the plan's disambiguated labels")
    }

    func testScannerAndPeerFormattedLabelsDoNotDoubleTheirProfile() throws {
        let id = "hermes-conversation-" + String(repeating: "a", count: 64)
        let kinds: [HermesConversationMetadata.Kind] = [.conversation, .unresolved]
        for kind in kinds {
            let metadata = try XCTUnwrap(HermesConversationMetadata.make(machineID: "fixture", profileName: "profile",
                profileLabel: "Fixture profile", kind: kind))
            for multiple in [false, true] {
                let expected = multiple ? metadata.rowLabel(conversationID: id, title: "Same title", multiple: true)
                    : "Fixture profile"
                let published = metadata.rowLabel(conversationID: id, title: "Same title", multiple: multiple)
                var native = local(id)
                native.hermesConversation = metadata
                native.displayNameOverride = published
                var peer = PeerSession(id: id, provider: "hermes", displayName: published, operationalState: "working")
                peer.hermesConversation = metadata
                XCTAssertEqual(plan([], local: [native]).tasks.first?.name, expected)
                XCTAssertEqual(plan([peer]).tasks.first?.name, expected)
                XCTAssertEqual(native.displayName, published, "Source labels remain unmodified")
            }
        }
    }

    func testWaitingRootWithWorkingChildIsWorkButHistoricalChildrenAreNot() {
        let peer = PeerSession(id: "waiting", status: "available", operationalState: "free", children: [
            PeerChild(id: "live", status: "working"), PeerChild(id: "dead", status: "dead"),
            PeerChild(id: "ended", status: "completed"), PeerChild(id: "idle", status: "available")])
        let activity = plan([peer])
        XCTAssertEqual(activity.tasks.count, 1)
        XCTAssertEqual(activity.activeAgentCount, 1)
        XCTAssertEqual(activity.agentRows.map(\.activeAgents), [1])
        XCTAssertNil(activity.taskRows.first?.taskStartedAt, "Session start is not a task clock")
        XCTAssertEqual(plan([PeerSession(id: "delegating", operationalState: "agentsWorking")]).tasks.count, 1)
    }

    /// #42 review 1: a peer row busy only with a background shell or monitor
    /// keeps its badge but takes no Active Tasks slot from real work.
    func testBackgroundOnlyPeerRowTakesNoActiveTaskSlot() {
        let headless = [PeerChild(id: "headless", status: "available")]
        let backgroundOnly = PeerSession(id: "background", status: "available", operationalState: "agentsWorking",
                                         shellCount: 1, monitorCount: 0, children: headless)
        let monitorOnly = PeerSession(id: "monitor", status: "available", operationalState: "agentsWorking",
                                      shellCount: 0, monitorCount: 1, children: [])
        let real = (1...5).map { PeerSession(id: "real-\($0)", status: "working", operationalState: "working", children: []) }
        let activity = plan([backgroundOnly, monitorOnly] + real)
        XCTAssertEqual(activity.entries.count, 7)
        XCTAssertEqual(activity.tasks.map(\.id.session), real.map(\.id))
        XCTAssertEqual(activity.taskRows.map(\.id.session), real.map(\.id), "all five real tasks stay visible")
        XCTAssertEqual(activity.activeAgentCount, 0)
        XCTAssertTrue(activity.entries.filter { !$0.hasActiveWork }.allSatisfy { $0.taskStartedAt == nil })

        // Controls: a working agent beside the shell, and an older sender
        // that reports no background work, stay tasks.
        let withAgent = PeerSession(id: "agent", status: "available", operationalState: "agentsWorking",
                                    shellCount: 1, monitorCount: 0, children: [PeerChild(id: "a", status: "working")])
        XCTAssertEqual(plan([withAgent]).tasks.count, 1)
        XCTAssertEqual(plan([withAgent]).activeAgentCount, 1)
        XCTAssertEqual(plan([PeerSession(id: "old", status: "available", operationalState: "agentsWorking",
                                         children: [])]).tasks.count, 1)
    }

    func testUnknownRootDoesNotBecomeWorkingFromOldTimerOrContext() {
        for children in [[], [PeerChild(id: "retained", status: "working")]] {
            let peer = PeerSession(id: "unknown", status: "working", operationalState: "future-state",
                contextUsed: 10000, timestamps: PeerTimestamps(startedAt: .distantPast,
                    currentTaskStartedAt: .distantPast), children: children)
            XCTAssertTrue(plan([peer]).tasks.isEmpty)
            XCTAssertEqual(plan([peer]).activeAgentCount, 0)
            XCTAssertTrue(plan([peer]).hasReportedAgentCoverage)
            XCTAssertEqual(PeerRules.operationalAvailability(peer), .unavailable)
        }
    }

    func testDeadAndEndedRootsAreExcludedEvenWithWorkingChildren() {
        let child = [PeerChild(id: "historical", status: "working")]
        let peers = [PeerSession(id: "dead", status: "dead", children: child),
            PeerSession(id: "ended", operationalState: "working", timestamps: PeerTimestamps(endedAt: Date()), children: child)]
        var dead = local(); dead.isAlive = false
        XCTAssertTrue(plan(peers, local: [dead]).entries.isEmpty)
    }

    func testLocalDelegatedWorkAndCompletedChildExclusion() {
        var root = local(working: false)
        root.subagents = [SubagentInfo(id: "child", displayName: "Fixture helper", description: "",
            subagentType: "agent", model: "fixture", tokenCount: 0, estimatedCostUSD: 0,
            isActive: true, startDate: nil, lastActiveDate: nil, didComplete: false)]
        XCTAssertTrue(root.hasActiveWork)
        XCTAssertEqual(plan([], local: [root]).tasks.count, 1)
        XCTAssertEqual(plan([], local: [root]).activeAgentCount, 1)
        root.subagents[0].didComplete = true
        XCTAssertTrue(plan([], local: [root]).tasks.isEmpty)
        XCTAssertEqual(plan([], local: [root]).activeAgentCount, 0)
    }

    func testNilUnknownAndPotentiallyTruncatedChildrenStayReportedCoverage() {
        for children: [PeerChild]? in [nil, [], [PeerChild(id: "unknown", status: "future-state")],
            (1...DomainTiming.Peer.maxDecodedChildrenPerSession).map { PeerChild(id: "c-\($0)", status: "working") }] {
            let activity = plan([PeerSession(id: "root", operationalState: "free", children: children)])
            XCTAssertTrue(activity.hasReportedAgentCoverage)
            XCTAssertEqual(activity.activeAgentCount, (children ?? []).filter(\.isWorking).count)
            XCTAssertNotEqual(activity.agentCountText, "\(activity.activeAgentCount)")
        }
    }

    func testLocalAuthorityLossDoesNotResurrectRetainedWork() {
        var root = local(working: true)
        root.hasAuthoritativeOperationalStatus = false
        root.subagents = [SubagentInfo(id: "retained", displayName: "Fixture helper", description: "",
            subagentType: "agent", model: "fixture", tokenCount: 0, estimatedCostUSD: 0,
            isActive: true, startDate: nil, lastActiveDate: nil, didComplete: false)]
        let activity = plan([], local: [root])
        XCTAssertTrue(activity.tasks.isEmpty)
        XCTAssertEqual(activity.activeAgentCount, 0)
        XCTAssertTrue(activity.hasReportedAgentCoverage)
        XCTAssertTrue(root.currentTaskIsActive, "Projection may not mutate scanner-owned sessions")
        XCTAssertEqual(root.subagents.count, 1)
    }

    func testFreshnessBoundarySuppliesOnlyVisibleLiveRows() {
        // PeerStateClient.visibleSessions has this same live-only gate; the
        // projection deliberately cannot read a retained PeerState snapshot.
        let now = Date()
        let peer = PeerSession(id: "root", operationalState: "working")
        for age: TimeInterval in [0, 86400] {
            let freshness = PeerRules.freshness(.init(lastSuccessAt: now.addingTimeInterval(-age),
                lastAdvanceAt: now.addingTimeInterval(-age), hasTimestamp: true), now: now)
            let visible = freshness == .live ? PeerRules.visibleSessions([peer]) : []
            XCTAssertEqual(plan(visible).tasks.count, age == 0 ? 1 : 0)
        }
        let unreachable = PeerRules.freshness(.init(lastSuccessAt: nil, lastAdvanceAt: nil, hasTimestamp: false), now: now)
        XCTAssertEqual(unreachable, .unreachable)
        XCTAssertTrue(plan([]).tasks.isEmpty)
    }

    @MainActor
    func testAlertWordingRendersForZeroOneAndMultipleAlerts() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let activity = plan([])
        let rows = [0, 1, 2].map { count in
            (summary: activity.summary(alertCount: count),
             badge: "\(count) \(DashboardOverviewActivity.alertLabel(count: count))")
        }
        XCTAssertTrue(rows[0].summary.hasSuffix("0 local alerts"))
        XCTAssertTrue(rows[1].summary.hasSuffix("1 local alert"))
        XCTAssertTrue(rows[2].summary.hasSuffix("2 local alerts"))
        XCTAssertEqual(rows.map(\.badge), ["0 Alerts · this Mac", "1 Alert · this Mac", "2 Alerts · this Mac"])
        let peer = PeerSession(id: "alert-fixture", displayName: "Fixture task",
                               operationalState: "working", children: [PeerChild(id: "worker", status: "working")])
        XCTAssertTrue(plan([peer]).summary(alertCount: 1).contains(" agent · 1 local alert"))

        let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 8) {
            ForEach(rows.indices, id: \.self) { index in
                Text(rows[index].summary)
                Text(rows[index].badge)
            }
        }.padding(12))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let output = ProcessInfo.processInfo.environment["VISUALIZER_RENDER_DIR"] {
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: output).appendingPathComponent("overview-alert-counts.png"))
        }
    }

    @MainActor
    func testNormalizedRowsRenderInBothThemesAtBothDensities() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        // Offscreen components only; no scanner, preferences, listener or app control.
        let activity = plan([PeerSession(id: "render-peer", displayName: "Fixture peer task",
            operationalState: "working", children: [PeerChild(id: "child", status: "working")])], local: [local()])
        for theme in VisualTheme.allCases {
            for width: CGFloat in [480, 640] {
                let content = VStack(alignment: .leading) {
                    ForEach(activity.taskRows) { OverviewActivityRow(entry: $0, agents: false) }
                    ForEach(activity.agentRows) { OverviewActivityRow(entry: $0, agents: true) }
                    Text(DashboardOverviewActivity.coverageText)
                }.padding(16).frame(width: width).fixedSize(horizontal: false, vertical: true)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 800),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.contentView = nil; window.close() }
                window.contentView = host // Never ordered front or activated.
                host.layoutSubtreeIfNeeded()
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
            }
        }
    }

    func testBadgeCompactAndFullWiringUsesOneVisibleSourcePlan() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func source(_ relative: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
        }
        let app = "visualizer/visualizer/ClaudeVisualizer/"
        let detail = try source(app + "Views/DetailWindowView.swift")
        let full = try source(app + "Views/DashboardOverviewView.swift")
        let client = try source(app + "Services/PeerStateClient.swift")
        XCTAssertTrue(detail.contains("visiblePeerSessions: peer.visibleSessions"))
        let overviewStart = try XCTUnwrap(detail.range(of: "private var overviewSection: some View {"))
        let overviewEnd = try XCTUnwrap(detail.range(of: "// MARK: Limits-first layout",
                                                     range: overviewStart.upperBound..<detail.endIndex))
        let overview = String(detail[overviewStart.upperBound..<overviewEnd.lowerBound])
        XCTAssertTrue(overview.contains("let layout = DashboardOverviewRules.layout(style: overviewStyle, isCompactMode: isCompactMode)"))
        let compactBranch = """
                        if layout.showsCompactChips {
                            compactOverviewRow(activity: activity, showsAlertChip: layout.showsCompactAlertChip)
                        }
        """
        XCTAssertTrue(overview.contains(compactBranch),
                      "Compact chips must consume the shared visible activity plan under the compact layout condition; only their alert chip follows the panel choice")
        let panelBranch = """
                        if layout.showsLargePanel {
                            DashboardOverviewView(scanner: scanner, activity: activity)
                        }
        """
        XCTAssertTrue(overview.contains(panelBranch),
                      "The full panel must consume the same activity plan under the large-panel layout condition")
        XCTAssertEqual(detail.components(separatedBy: "DashboardOverviewActivity(local:").count - 1, 1)
        XCTAssertTrue(detail.contains("activity.tasks.count"))
        XCTAssertTrue(detail.contains("activity.agentCountText"))
        for view in [detail, full] {
            XCTAssertTrue(view.contains("ForEach(activity.taskRows)"))
            XCTAssertTrue(view.contains("ForEach(activity.agentRows)"))
        }
        XCTAssertTrue(client.contains("guard freshness == .live, let state else { return [] }"))
        XCTAssertTrue(client.contains("return PeerRules.visibleSessions(state.sessions)"))
    }
}
