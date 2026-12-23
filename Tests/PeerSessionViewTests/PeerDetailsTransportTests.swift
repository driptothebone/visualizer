import Foundation
import AppKit
import SwiftUI
import TicToolsTheme
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class PeerDetailsTransportTests: XCTestCase {
    @MainActor
    func testRealExporterNetworkProjectionAndDecoderRetainSafeDetailsAbove24() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!)
            .appendingPathComponent("peer-details-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("state.json")
        var session = goldenNativeSession(.init(id: "details-root", provider: "hermes", displayName: "Fixture profile",
            status: "working", operationalState: "working"))
        session.toolCounts = ["Read": 7, "terminal": 2, "/fixture/private": 99, "sh -c private-command": 99]
        session.subagents = (1...30).map { index in
            var child = SubagentInfo(id: "fixture-child-\(index)", displayName: "Agent \(index)",
                description: "private transcript /fixture/private", subagentType: "agent",
                model: "fixture-child-model-\(index)", tokenCount: index * 100, estimatedCostUSD: 0,
                isActive: index % 2 == 0, activeTools: ["Read", "sh -c private-command"],
                startDate: nil, lastActiveDate: nil, didComplete: index % 2 != 0, toolUseCount: index)
            child.toolCounts = ["Read": index, "/fixture/private": 99]
            return child
        }
        ExternalStateExporter(outputURL: output, blobWorldOutputURL: directory.appendingPathComponent("blob.json")).export(
            claudeSessions: [], codexSessions: [], hermesSessions: [session], claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let local = try Data(contentsOf: output)
        let wire = try NetworkStateProjection.encode(local)
        let remote = try XCTUnwrap(PeerState.decode(wire).sessions.first)
        XCTAssertEqual(remote.toolCounts, ["Read": 7, "terminal": 2], "real peer projection must not discard safe tool breakdowns")
        XCTAssertEqual(remote.children?.count, 30, "24 must not be mistaken for a transport roster ceiling")
        XCTAssertEqual(remote.children?.last?.model, "fixture-child-model-30")
        XCTAssertEqual(remote.children?.last?.toolCounts, ["Read": 30])
        XCTAssertEqual(remote.children?.last?.activeTools, ["Read"])
        XCTAssertEqual(remote.children?.last?.toolCallCount, 30)
        XCTAssertEqual(remote.children?.last?.tokens?.total, 3000)
        XCTAssertEqual(remote.children?.filter(\.isWorking).count, 15)
        let text = String(decoding: wire, as: UTF8.self)
        for privateValue in ["private-command", "/fixture/private", "private transcript"] {
            XCTAssertFalse(text.contains(privateValue), "no commands, paths or transcripts may be shared")
        }
    }

    /// #179: a Codex spawned agent nobody read usage for has no token total
    /// and no cost on the wire; a measured 0 stays a 0.
    @MainActor
    func testACodexAgentWithoutAReadingIsUnknownAndAMeasuredZeroIsZero() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!)
            .appendingPathComponent("codex-agent-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("state.json")
        var session = goldenNativeSession(.init(id: "codex-root", provider: "codex", displayName: "fixture",
            status: "working", operationalState: "working"))
        session.provider = .codex
        session.subagents = [("unread", false), ("zero", true)].map { name, read in
            SubagentInfo(id: name, displayName: name, description: "", subagentType: "explorer", model: "gpt-5.5",
                         tokenCount: 0, estimatedCostUSD: 0, isActive: true, startDate: nil, lastActiveDate: nil,
                         didComplete: false, usageWasRead: read)
        }
        ExternalStateExporter(outputURL: output, blobWorldOutputURL: directory.appendingPathComponent("blob.json")).export(
            claudeSessions: [], codexSessions: [session], claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let wire = try NetworkStateProjection.encode(Data(contentsOf: output))
        let children = try XCTUnwrap(PeerState.decode(wire).sessions.first?.children)
        XCTAssertEqual(children.count, 2)
        XCTAssertEqual(children.map { $0.tokens?.total }, [nil, 0])
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        let rows = try XCTUnwrap((raw["sessions"] as? [[String: Any]])?.first?["children"] as? [[String: Any]])
        XCTAssertEqual(rows.map { ($0["costs"] as? [String: Any])?["totalUSD"] == nil }, [true, false])
    }

    @MainActor
    func testNativeSectionsAreIndependentlyCollapsedInBothThemes() throws {
        _ = NSApplication.shared
        let session = PeerSession(id: "native-fixture", provider: "hermes", model: "fixture-parent-model",
            toolCounts: ["Read": 7, "terminal": 2],
            children: (1...30).map { PeerChild(id: "child-\($0)", displayName: "Agent \($0)", role: "agent",
                status: "working", model: "fixture-child-model", toolCallCount: $0, toolCounts: ["Read": $0]) })
        for theme in VisualTheme.allCases {
            func height(parent: Bool, agents: Bool = false, tools: Bool = false) -> CGFloat {
                let host = NSHostingView(rootView: PeerSessionRowView(session: session, now: Date(timeIntervalSince1970: 1), peerLabel: "Other Mac", initiallyExpanded: parent,
                    agentsExpanded: agents, toolsExpanded: tools)
                    .frame(width: 420).fixedSize(horizontal: false, vertical: true)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false))
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
            let closed = height(parent: false)
            let parentOnly = height(parent: true)
            let agentsOnly = height(parent: true, agents: true)
            let toolsOnly = height(parent: true, tools: true)
            let both = height(parent: true, agents: true, tools: true)
            XCTAssertGreaterThan(parentOnly, closed)
            XCTAssertGreaterThan(agentsOnly, parentOnly + 300, "all 30 retained children can expand")
            XCTAssertGreaterThan(toolsOnly, parentOnly)
            XCTAssertLessThan(toolsOnly, agentsOnly)
            XCTAssertGreaterThan(both, agentsOnly)
            XCTAssertEqual(height(parent: true), parentOnly, accuracy: 1, "opening parent alone never implicitly opens subsections")
        }
    }

    func testPrivateImportKeepsDistinctProfilesAndMixedLocalTotals() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!)
            .appendingPathComponent("peer-usage-labels-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try UsageLedgerStore(path: directory.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        let source = CLILedgerMeasurementSource.codexCLI
        let timestamp = Int64(ISO8601DateFormatter().date(from: "2026-10-20T12:00:00Z")!.timeIntervalSince1970 * 1000)
        func fact(_ index: Int, profile: String) -> UsageLedgerFact {
            UsageLedgerFact(installationID: "remote-install", measurementSource: source,
                sourceEventID: "fixture-event-\(index)", sourceRevision: 1, harness: .hermes,
                profileID: profile, childSessionID: "fixture-session-\(index)", provider: "fixture-provider", model: "fixture-model",
                billingClass: .meteredAPI, quality: .reconstructed, periodGrain: .day, dayKey: "2026-10-20",
                counts: .init(totalTokens: Int64(index * 100)), sourceAtMs: timestamp, observedAtMs: timestamp)
        }
        func document(_ facts: [UsageLedgerFact], shareNames: Bool) throws -> PeerUsageExchange.Document {
            try XCTUnwrap(PeerUsageExchange.decode(PeerUsageExchange.encode(.init(
                installationID: "remote-install", machineID: "remote-machine", machineName: nil,
                ledgerSchema: UsageLedgerStore.currentSchemaVersion, facts: facts, shareNames: shareNames))))
        }
        let privateDocument = try document([fact(1, profile: "alpha"), fact(2, profile: "beta")], shareNames: false)
        XCTAssertEqual(privateDocument.facts.count, 2, "valid synthetic facts survive wire decode")
        let plan = try UsageLedgerMachineImport.plan(peerDocument: privateDocument, store: store, localMachineID: "local-machine")
        let expectedKeys = Set(["alpha", "beta"].map { PeerUsageExchange.pseudonym("profile", $0) })
        XCTAssertEqual(Set(plan.facts.compactMap(\.profileID)), expectedKeys)
        _ = try store.importMachinePlan(plan, importedAtMs: 1, live: true)
        let filter = UsageLedgerFilter(grain: .day, periodFrom: "2026-10-20", periodTo: "2026-10-20", measurementSources: [source])
        let peerOnly = try store.query(filter, grouping: [.profile], limit: 10)
        XCTAssertEqual(peerOnly.aggregates.count, 2)
        let peerKeys = peerOnly.aggregates.compactMap { $0.groupKey.first ?? nil }
        XCTAssertEqual(Set(peerKeys), expectedKeys)
        XCTAssertEqual(Set(peerKeys.map(UsageReportDashboard.profileDisplayName)).count, 2)
        XCTAssertEqual(peerOnly.aggregates.reduce(Int64(0)) { $0 + ($1.counters.totalTokens ?? 0) }, 300)
        var local = fact(3, profile: "local-builder")
        local.installationID = "local-install"
        try store.registerInstallation(installationID: "local-install", machineID: "local-machine", createdAtMs: 0)
        _ = try store.apply(facts: [local])
        let mixed = try store.query(filter, grouping: [.profile], limit: 10)
        XCTAssertEqual(mixed.aggregates.count, 3)
        XCTAssertEqual(mixed.aggregates.reduce(Int64(0)) { $0 + ($1.counters.totalTokens ?? 0) }, 600)
        let sharedDocument = try document([fact(4, profile: "alpha")], shareNames: true)
        let sharedPlan = try UsageLedgerMachineImport.plan(peerDocument: sharedDocument, store: store, localMachineID: "local-machine")
        XCTAssertEqual(sharedPlan.facts.first?.profileID, "alpha", "already consented labels remain readable")
    }

    func testPrivateProfilesAndSessionsRemainReadableDistinctAndStable() {
        let first = PeerUsageExchange.pseudonym("profile", "synthetic-first")
        let second = PeerUsageExchange.pseudonym("profile", "synthetic-second")
        XCTAssertEqual(UsageReportDashboard.profileDisplayName(first), "Other machine · profile " + first.dropFirst(4).prefix(8))
        XCTAssertNotEqual(UsageReportDashboard.profileDisplayName(first), UsageReportDashboard.profileDisplayName(second))
        let collision = String(first.dropLast()) + (first.last == "a" ? "b" : "a")
        let labels = UsageReportDashboard.profileDisplayNames([first, collision, "local-profile"])
        XCTAssertNotEqual(labels[first], labels[collision])
        XCTAssertEqual(labels, UsageReportDashboard.profileDisplayNames([collision, "local-profile", first]))
        XCTAssertEqual(UsageReportDashboard.profileDisplayName("local-profile"), "Local-profile")
        XCTAssertEqual(UsageReportDashboard.profileDisplayName("pu2-invalid"), "Pu2-invalid")
        let label = UsageReportDashboard.fallbackSessionLabel(pseudonym: first, profile: nil, harness: "hermes")
        XCTAssertTrue((label.title + (label.subtitle ?? "")).contains(String(first.dropFirst(4).prefix(8))))
    }
}
