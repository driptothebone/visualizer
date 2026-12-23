import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
import TicToolsTheme
@testable import ClaudeVisualizer

final class PeerPresentationMatrixTests: XCTestCase {
    @MainActor
    private func snapshot<V: View>(_ content: V, width: CGFloat) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host // Never ordered front, activated or shown.
        host.layoutSubtreeIfNeeded()
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private func pixels(_ bitmap: NSBitmapImageRep) throws -> Data {
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        var result = Data()
        for row in 0..<bitmap.pixelsHigh {
            result.append(bytes.advanced(by: row * bitmap.bytesPerRow),
                          count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
        }
        return result
    }

    @MainActor
    func testNativeLimitsPanelMatrix() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let now = Date()
        func window(_ percent: Int, ago: TimeInterval = 30, untilReset: TimeInterval = 86_400) -> RateLimits.RateWindow {
            .init(usedPercentage: percent, resetsAt: now.addingTimeInterval(untilReset), windowType: .sevenDay,
                  observedAt: now.addingTimeInterval(-ago))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let historyStore = QuotaHistoryStore(url: folder.appendingPathComponent("quota.json"), now: now)
        let scope = QuotaHistoryScope(provider: "claude", source: "statusline", profile: "local")
        let record = QuotaHistoryRecord(
            scope: scope, account: "a1234567890123456789", windowID: "fableWeekly", durationMinutes: 10080, percentage: 9,
            observedAt: now.addingTimeInterval(-3600), resetsAt: now.addingTimeInterval(86400))
        try historyStore.record([record], now: now)
        let history = historyStore.read(scope: scope, account: nil, since: nil, now: now).map(QuotaHistoryPresentation.init)
        XCTAssertEqual(history.count, 1)
        let current = RateLimits(sevenDay: window(47), fableWeekly: window(15))
        let stale = RateLimits(sevenDay: window(47, ago: 1800))
        let reset = RateLimits(sevenDay: window(47, ago: 900, untilReset: -1), fableWeekly: window(15))
        let second = RateLimits(sevenDay: window(64), fableWeekly: window(88))
        let states: [(String, RateLimits?, [QuotaHistoryPresentation], RateLimits?)] = [
            ("current", current, history, nil), ("stale", stale, history, nil),
            ("just-reset", reset, [], nil), ("loading", nil, [], nil),
            ("two-accounts", current, [], second)
        ]
        let width: CGFloat = 420
        let visible = RateLimitRowVisibility.Decision(showFiveHour: true, showWeekly: true, showFable: true)
        let output = ProcessInfo.processInfo.environment["VISUALIZER_RENDER_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        }
        if let output {
            let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNNER_TEMP"]
                ?? ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
            XCTAssertTrue(output.path.hasPrefix(scratch.path + "/"))
            guard output.path.hasPrefix(scratch.path + "/") else { return }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        }
        for theme in VisualTheme.allCases {
            for (name, limits, history, other) in states {
                let view = VStack(spacing: 0) {
                    RateLimitsView(rateLimits: limits, provider: .claude, providerLabel: "Claude",
                                   history: history, visibilityOverride: visible)
                    if let other {
                        RateLimitsView(rateLimits: other, provider: .claude, providerLabel: "Claude · Fixture account",
                                       visibilityOverride: visible)
                    }
                }
                .frame(width: width).fixedSize(horizontal: false, vertical: true)
                .background(theme == .standard ? Color.white : Color.black)
                .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                .environment(\.colorScheme, theme == .standard ? .light : .dark)
                let bitmap = try snapshot(view, width: width)
                XCTAssertGreaterThan(bitmap.pixelsHigh, 45, name)
                if let output {
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        .write(to: output.appendingPathComponent("limits-\(name)-\(theme.rawValue).png"))
                }
            }
        }
    }

    @MainActor
    func testConcurrentHermesNativeMatrix() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let now = Date()
        let raw: [[String: Any]] = (1...3).map { index in
            ["id": "render-root-\(index)", "source": "telegram",
             "title": "Same long conversation title for layout and identity",
             "startedAt": now.timeIntervalSince1970 - 100, "lastActivityAt": now.timeIntervalSince1970 - 1,
             "activityDescription": "",
             "contextWindowUsed": index * 2000, "model": "fixture-model-\(index)"]
        } + [["id": "render-orphan", "source": "telegram", "parentSessionID": "unavailable-ancestor",
              "title": "Ancestry not available", "inputTokens": 1, "startedAt": now.timeIntervalSince1970 - 80]]
        var records = try XCTUnwrap(HermesSessionRules.decodeSQLiteSessionRows(
            JSONSerialization.data(withJSONObject: raw), fallbackProfileName: "fixture-profile"))
        // Render the admission-only Working branch in both themes: no tool
        // activity text or lease is needed once the gateway has started a turn.
        let admitted = try XCTUnwrap(records.firstIndex { $0.id == "render-root-2" })
        records[admitted].turnLeaseObserved = true
        records[admitted].gatewayTurnAdmitted = true
        let settings = HermesProviderScanService.ProfileSettings(model: "fixture-default", provider: "fixture-provider",
            effort: nil, fallbackActive: false, contextWindowLimit: 8192, maxOutputTokens: nil,
            compressionRatio: nil, codexGPTRouteAutoraise: false, compressionModelThresholds: [:], compressionTokenCap: nil)
        let inputs = HermesSessionRules.profileRows(profileName: "fixture-profile", gatewayRunning: true,
            sessions: records, now: now, trackedProfiles: ["fixture-profile"]).map {
            HermesProviderScanService.Snapshot(row: $0, profileName: "fixture-profile", settings: settings, records: records,
                hasAuthoritativeUsageTelemetry: true, hasAuthoritativeOperationalStatus: true,
                sourceObservedAt: now, evaluatedAt: now, ledgerSweep: nil)
        }
        let sessions = HermesProviderScanService.materialize(inputs, machineID: "fixture-machine")
        let plan = HermesProfilePresentation.plan(sessions)
        let heading = try XCTUnwrap(plan.headings.values.first)
        XCTAssertEqual(heading.count, 4)
        XCTAssertEqual(heading.unresolvedCount, 0)
        let navigation = NavigationState()
        var epsilon = try XCTUnwrap(sessions.last)
        epsilon.displayNameOverride = "Epsilon"
        epsilon.hermesConversation = .make(machineID: "fixture-machine", profileName: "epsilon", profileLabel: "Epsilon", kind: .conversation)
        let renderSessions = Array(sessions.dropLast()) + [epsilon]
        let sectionedPlan = HermesProfilePresentation.plan(renderSessions)
        XCTAssertEqual(sectionedPlan.sections.count, 2)
        for theme in VisualTheme.allCases {
            for width: CGFloat in [480, 640] {
                let defaults = isolatedDefaults("concurrent-render")
                defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
                let content = VStack(alignment: .leading, spacing: 8) {
                    Text("Synthetic concurrent profile — native production rows").font(.caption2)
                    ForEach(sectionedPlan.sections) { section in
                        HermesProfileSection(heading: section.heading, summary: { expanded in
                            if let aggregate = section.aggregate { CompactSessionRowView(session: aggregate, concurrentSessions: renderSessions, profileExpanded: expanded) }
                        }) {
                            ForEach(section.rows) { session in CompactSessionRowView(session: session, concurrentSessions: renderSessions) }
                        }
                    }
                    Divider()
                    ForEach(sectionedPlan.sections) { section in
                        HermesProfileSection(heading: section.heading, summary: { expanded in
                            if let aggregate = section.aggregate { DetailSessionRowView(session: aggregate, navigation: navigation, profileExpanded: expanded) }
                        }) {
                            ForEach(section.rows) { session in DetailSessionRowView(session: session, navigation: navigation) }
                        }
                    }
                }
                .padding(16).frame(width: width).fixedSize(horizontal: false, vertical: true)
                .background(theme == .standard ? Color.white : Color.clear)
                .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                .environment(\.colorScheme, theme == .standard ? .light : .dark).defaultAppStorage(defaults)
                let image = try snapshot(content, width: width)
                XCTAssertGreaterThan(image.pixelsHigh, 180)
                if let directory = ProcessInfo.processInfo.environment["VISUALIZER_PEER_RENDER_DIR"] {
                    let output = URL(fileURLWithPath: directory).standardizedFileURL
                    let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNNER_TEMP"]
                ?? ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
                    XCTAssertTrue(output.path.hasPrefix(scratch.path + "/"))
                    guard output.path.hasPrefix(scratch.path + "/") else { return }
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try XCTUnwrap(image.representation(using: .png, properties: [:]))
                        .write(to: output.appendingPathComponent("concurrent-\(theme.rawValue)-\(Int(width)).png"))
                }
            }
        }
    }

    @MainActor
    func testNativePeerAndWeeklyCoverageMatrix() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let output = ProcessInfo.processInfo.environment["VISUALIZER_PEER_RENDER_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        }
        if let output {
            let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNNER_TEMP"]
                ?? ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
            XCTAssertTrue(output.path.hasPrefix(scratch.path + "/"), "exports stay in the explicit task scratch")
            guard output.path.hasPrefix(scratch.path + "/") else { return }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        }
        let children = [
            PeerChild(id: "fixture-child-a", displayName: "Synthetic helper A", role: "agent", status: "working", model: "gpt-6.1-sol"),
            PeerChild(id: "fixture-child-b", displayName: "Synthetic helper B", role: "agent", status: "dead", model: "claude-sonnet-4-5")
        ]
        let session = PeerSession(id: "fixture-parent", provider: "hermes", displayName: "Synthetic Hermes parent",
                                  role: "session", status: "available", model: "gpt-6.1-sol",
                                  contextUsed: 12_400, contextLimit: 200_000, contextFraction: 0.062,
                                  toolCounts: ["Bash": 7, "Read": 3], toolCallCount: 10, children: children)
        var manifest: [[String: Any]] = []
        for theme in VisualTheme.allCases {
            for width: CGFloat in [480, 640] {
                let defaults = isolatedDefaults("peer-view-fixture")
                defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
                func content(scopeVisible: Bool) -> some View {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Synthetic view fixtures — not a live app capture").font(.caption2)
                        WeeklyCoverageNotice().opacity(scopeVisible ? 1 : 0)
                        Divider()
                        Text("Parent opened; independent sections remain closed").font(.caption2)
                        PeerSessionRowView(session: session, now: Date(timeIntervalSince1970: 1_790_000_000),
                                           peerLabel: "Fixture Mac", initiallyExpanded: true)
                        Divider()
                        Text("Sections explicitly expanded").font(.caption2)
                        PeerSessionRowView(session: session, now: Date(timeIntervalSince1970: 1_790_000_000),
                                           peerLabel: "Fixture Mac", initiallyExpanded: true,
                                           agentsInitiallyExpanded: true, toolsInitiallyExpanded: true)
                    }
                    .padding(16)
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(theme == .standard ? Color.white : Color.clear)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                    .environment(\.colorScheme, theme == .standard ? .light : .dark)
                    .defaultAppStorage(defaults)
                }
                let bitmap = try snapshot(content(scopeVisible: true), width: width)
                let repeated = try snapshot(content(scopeVisible: true), width: width)
                let withoutScope = try snapshot(content(scopeVisible: false), width: width)
                let actual = try pixels(bitmap)
                XCTAssertTrue(actual == (try pixels(repeated)), "identical native fixture must render deterministically")
                XCTAssertFalse(actual == (try pixels(withoutScope)), "scope notice must actually paint native pixels")
                // Exact caption wording/contrast is reviewed in these PNGs.
                // OCR was trialled, but misread visibly legible small native
                // text; it is not a reliable UI-regression verdict here.
                if let output {
                    let url = output.appendingPathComponent("peer-\(theme.rawValue)-\(Int(width)).png")
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
                    manifest.append(["theme": theme.rawValue, "width_points": width,
                                     "pixel_width": bitmap.pixelsWide, "pixel_height": bitmap.pixelsHigh,
                                     "path": url.path, "scope_pixels_differ": actual != (try pixels(withoutScope)),
                                     "scope": "synthetic offscreen native components; not installed/runtime acceptance"])
                }
            }
        }
        if let output {
            XCTAssertEqual(manifest.count, VisualTheme.allCases.count * 2)
            try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("manifest.json"))
        }
    }
}
