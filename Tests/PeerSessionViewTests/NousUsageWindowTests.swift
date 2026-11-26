import AppKit
import SwiftUI
import XCTest
import TicToolsTheme
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class NousUsageWindowTests: XCTestCase {
    private let now = Date().addingTimeInterval(-2)

    private func envelope(bp: Int = 7612, credits: Bool = true, gauges: String? = nil) -> Data {
        let reset = Int64(now.addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        let rows = (gauges ?? """
        [{"id":"day","scope":"all","label":"Today","used_bp":\(bp),"resets_at_ms":\(reset)},
         {"id":"top_tier","scope":"top_tier","label":"Large models","used_bp":10000}]
        """).replacingOccurrences(of: "\n", with: "")
        return Data("{\"state\":\"ok\",\(credits ? "\"totalUsable\":\"18.40\"," : "")\"gauges\":\(rows),\"pausedReason\":\"payment_past_due\"}".utf8)
    }

    private func reading(_ data: Data) throws -> NousUsageWindowObservation {
        switch NousPortalProbeParser.parse(data, observedAt: now) {
        case .balance(let value): return try XCTUnwrap(value.usageWindow)
        case .usageWindow(let value): return value
        default: XCTFail("fixture should decode"); throw CocoaError(.coderReadCorrupt)
        }
    }

    func testCreditAndGaugeOnlyDecoding() throws {
        for credits in [true, false] {
            let value = try reading(envelope(credits: credits))
            XCTAssertEqual(value.gauges.count, 2)
            XCTAssertEqual(value.gauges[0].usedPercent, 76.12)
            XCTAssertEqual(value.gauges[1].scope, "top_tier")
            XCTAssertEqual(value.gauges[1].usedPercent, 100)
            XCTAssertNil(value.gauges[1].resetsAt)
            XCTAssertEqual(value.pausedReason, "payment_past_due")
            XCTAssertEqual(value.observedAt, now)
        }
        if case .balance(let old) = NousPortalProbeParser.parse(Data(#"{"state":"ok","totalUsable":"18.40"}"#.utf8), observedAt: now) {
            XCTAssertNil(old.usageWindow, "old Hermes/probe stays compatible")
        } else { XCTFail("old credits envelope must still decode") }
    }

    func testMalformedGaugesDroppedIndividuallyAndResetUnknown() throws {
        let rows = #"[{"id":"future","scope":"future","used_bp":2},{"id":"bad","scope":"all","used_bp":true},{"id":"too-big","scope":"all","used_bp":10001},{"id":"bad/id","scope":"all","used_bp":1},{"id":"day","scope":"all","label":"<private/path>","used_bp":0,"resets_at_ms":999999999999999999},{"id":"day","scope":"all","used_bp":9999},null]"#
        let value = try reading(envelope(gauges: rows))
        XCTAssertEqual(value.gauges.count, 1)
        XCTAssertEqual(value.gauges[0].usedBP, 0)
        XCTAssertEqual(value.gauges[0].label, "day")
        XCTAssertNil(value.gauges[0].resetsAtMS)
    }

    func testRetentionKeepsAgeButEmptySuccessSupersedes() throws {
        let first = try reading(envelope())
        let failed = try XCTUnwrap(NousUsageWindowRetention.applying(.unavailable, to: first))
        XCTAssertEqual(failed.observedAt, first.observedAt)
        XCTAssertEqual(failed.gauges, first.gauges)
        XCTAssertFalse(failed.isCurrent(now: now))
        XCTAssertFalse(first.isCurrent(now: now.addingTimeInterval(901)))
        let empty = NousPortalProbeParser.parse(Data(#"{"state":"ok","gauges":[]}"#.utf8), observedAt: now)
        let replaced = try XCTUnwrap(NousUsageWindowRetention.applying(empty, to: failed))
        XCTAssertFalse(replaced.hasContent)
        XCTAssertFalse(NousUsageWindowRetention.applying(.unavailable, to: replaced)!.hasContent)
        XCTAssertNil(NousUsageWindowRetention.applying(.signedOut, to: first))
        XCTAssertTrue(NousUsageWindowRetention.applying(.signInExpired, to: first)!.currentUnknown)
        let oldStockSuccess = NousPortalProbeParser.parse(Data(#"{"state":"ok","totalUsable":"1"}"#.utf8), observedAt: now)
        XCTAssertNil(NousUsageWindowRetention.applying(oldStockSuccess, to: first))
    }

    func testVisibilityDefaultsRoundTripAndCurrentSafetyOverride() throws {
        XCTAssertTrue(try JSONDecoder().decode(ProviderRateLimitRowSelection.self, from: Data("{}".utf8)).nousGauges)
        let choice = ProviderRateLimitRowSelection(nousGauges: false)
        XCTAssertFalse(try JSONDecoder().decode(ProviderRateLimitRowSelection.self, from: JSONEncoder().encode(choice)).nousGauges)
        let first = try reading(envelope())
        XCTAssertEqual(first.visibleGauges(enabled: false, now: now).map(\.id), ["top_tier"])
        XCTAssertTrue(first.visibleGauges(enabled: false, now: now.addingTimeInterval(901)).isEmpty)
        let retained = NousUsageWindowRetention.applying(.unavailable, to: first)!
        XCTAssertTrue(retained.visibleGauges(enabled: false, now: now).isEmpty)
    }

    @MainActor
    func testSafeFieldsThroughRealExporterNetworkDashboardAndPeer() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("nous-wire-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("state.json")
        let value = try reading(envelope())
        let exporter = ExternalStateExporter(outputURL: output)
        exporter.export(claudeSessions: [], codexSessions: [], rateLimitRows: .init(nousGauges: false),
            claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0),
            codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), nousUsageWindow: value)
        let local = try Data(contentsOf: output)
        for bytes in [local, try NetworkStateProjection.encode(local), try JSONEncoder().encode(DashboardStateDTO(legacyExport: local))] {
            let peer = try PeerState.decode(bytes)
            let window = try XCTUnwrap(peer.nousUsageWindow)
            XCTAssertEqual(window.gauges, value.gauges)
            XCTAssertEqual(window.pausedReason, "payment_past_due")
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual((raw["rateLimitRows"] as? [String: Bool])?["nousGauges"], false)
        }
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        var window = try XCTUnwrap(raw["nousUsageWindow"] as? [String: Any])
        window["featured_model_ids"] = ["never-export-this"]
        window["auto_top_up_enabled"] = true
        window["pausedReason"] = "never-export-this"
        var gauges = window["gauges"] as! [[String: Any]]
        gauges[0]["private_detail"] = "never-export-this"
        window["gauges"] = gauges
        raw["nousUsageWindow"] = window
        let malicious = try JSONSerialization.data(withJSONObject: raw)
        for safe in [try NetworkStateProjection.encode(malicious), try JSONEncoder().encode(DashboardStateDTO(legacyExport: malicious))] {
            XCTAssertFalse(String(decoding: safe, as: UTF8.self).contains("never-export-this"))
            XCTAssertEqual(try PeerState.decode(safe).nousUsageWindow?.gauges.count, 2)
        }
        // Received observations are not implicitly re-exported by the local writer.
        exporter.export(claudeSessions: [], codexSessions: [], claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        XCTAssertNil(try PeerState.decode(Data(contentsOf: output)).nousUsageWindow)
    }

    func testNativeGaugeOnlyAccountMakesOtherPlansVisibleInBothLayouts() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repo.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("return showsDeepSeekBalance || showsOpenRouterAccount || hasNousUsageWindows"))
        XCTAssertEqual(source.components(separatedBy: "connectorLimitRows(observations, now: now)").count - 1, 2,
                       "both dashboard layouts use the same gauge-aware row owner")
        XCTAssertTrue(source.contains("NousUsageWindowRows(observation: window, enabled: prefs.showNousGauges"))
        let emptyPaused = try reading(envelope(gauges: "[]"))
        XCTAssertFalse(emptyPaused.hasContent, "without gauges, even a paused envelope adds no new rows")
    }

    func testOlderAndMalformedPeersRemainDecodable() throws {
        XCTAssertNil(try PeerState.decode(Data(#"{"sessions":[]}"#.utf8)).nousUsageWindow)
        XCTAssertNil(try PeerState.decode(Data(#"{"sessions":[],"nousUsageWindow":"bad"}"#.utf8)).nousUsageWindow)
        XCTAssertNil(NousUsageWindowObservation.fromJSON(["gauges": [], "observedAt": "2099-01-01T00:00:00Z"]))
    }

    @MainActor
    func testNativeRowsActuallyRenderBothThemesAndRetainedState() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for theme in VisualTheme.allCases {
            func pixels(_ value: NousUsageWindowObservation) throws -> Data {
                let host = NSHostingView(rootView: NousUsageWindowRows(observation: value, enabled: true, now: now)
                    .padding(12).frame(width: 420).fixedSize(horizontal: false, vertical: true)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let bytes = try XCTUnwrap(bitmap.bitmapData)
                var data = Data()
                for row in 0..<bitmap.pixelsHigh {
                    data.append(bytes.advanced(by: row * bitmap.bytesPerRow), count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
                }
                XCTAssertGreaterThan(Set(data).count, 1)
                return data
            }
            let first = try reading(envelope())
            let changed = try reading(envelope(bp: 1234))
            XCTAssertNotEqual(try pixels(first), try pixels(changed), "percentage must affect real \(theme) pixels")
            XCTAssertNotEqual(try pixels(first), try pixels(NousUsageWindowRetention.applying(.unavailable, to: first)!), "retained status must render")
        }
    }
}
