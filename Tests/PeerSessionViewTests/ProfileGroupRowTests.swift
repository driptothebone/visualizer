import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
import TicToolsTheme
@testable import ClaudeVisualizer

final class ProfileGroupRowTests: XCTestCase {
    func fixture() throws -> [PeerSession] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Fixtures/golden/live-sessions.json"))) as? [String: Any])
        return try PeerState.decode(JSONSerialization.data(withJSONObject: json["state"]!)).sessions
    }

    func testNoLegacyPlaceholderOrUnresolvedProducer() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("kind: row.sessionID == nil ? .placeholder"))
        XCTAssertTrue(source.contains("guard row.sessionID != nil else { return nil }"))
    }

    func testAggregateIsOneNormalRowNotHeadingAndStableUnderTelemetryChanges() throws {
        let rows = try fixture()
        let plan = HermesProfilePresentation.plan(rows)
        let group = try XCTUnwrap(plan.sections.first { $0.heading?.title == "Zulu" })
        let summary = try XCTUnwrap(group.aggregate)
        XCTAssertEqual(summary.name, "Zulu · 2")
        XCTAssertEqual(summary.status, "working")
        XCTAssertEqual(summary.contextFraction, 0.9)
        XCTAssertEqual(summary.timestamps?.lastActiveAt, group.rows.compactMap { $0.timestamps?.lastActiveAt }.max())
        XCTAssertEqual(group.rows.map { $0.hermesConversation?.ordinal }, [1, 2])
        XCTAssertNil(plan.sections.first { $0.rows.first?.name == "aardvark" }?.heading)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: source.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Views/HermesProfileHeading.swift"), encoding: .utf8)
        XCTAssertFalse(text.contains("Text(heading.title)"), "no title-style header is rendered")
    }

    @MainActor
    func testCollapsedDefaultTogglePersistenceAndNativeRenderMatrix() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let group = try XCTUnwrap(HermesProfilePresentation.plan(fixture()).sections.first { $0.heading?.title == "Zulu" })
        let heading = try XCTUnwrap(group.heading), aggregate = try XCTUnwrap(group.aggregate)
        let defaults = isolatedDefaults("profile-disclosure")
        let key = ProfileExpansionSettings.key(heading.profileID)
        XCTAssertFalse(defaults.bool(forKey: key))
        func height(compact: Bool, theme: VisualTheme, width: CGFloat, localMode: Bool) -> CGFloat {
            let view = HermesProfileSection(heading: heading, summary: { expanded in
                if compact && localMode {
                    CompactSessionRowView(session: goldenNativeSession(aggregate), profileExpanded: expanded)
                } else if localMode {
                    DetailSessionRowView(session: goldenNativeSession(aggregate), navigation: NavigationState(), profileExpanded: expanded)
                } else if compact {
                    CompactPeerSessionRowView(session: aggregate, now: Date(), peerLabel: "Fixture", profileExpanded: expanded)
                } else {
                    PeerSessionRowView(session: aggregate, now: Date(), peerLabel: "Fixture", profileExpanded: expanded)
                }
            }) {
                ForEach(group.rows) { row in
                    if compact && localMode { CompactSessionRowView(session: goldenNativeSession(row)) }
                    else if localMode { DetailSessionRowView(session: goldenNativeSession(row), navigation: NavigationState()) }
                    else if compact { CompactPeerSessionRowView(session: row, now: Date(), peerLabel: "Fixture") }
                    else { PeerSessionRowView(session: row, now: Date(), peerLabel: "Fixture") }
                }
            }
            .frame(width: width).fixedSize(horizontal: false, vertical: true)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .defaultAppStorage(defaults)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: width,height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.contentView = nil; window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded(); host.setFrameSize(host.fittingSize); host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
            return host.fittingSize.height
        }
        for theme in VisualTheme.allCases {
            for width: CGFloat in [480, 640] {
                for compact in [true, false] {
                    for localMode in [true, false] {
                    defaults.set(false, forKey: key)
                    let collapsed = height(compact: compact, theme: theme, width: width, localMode: localMode)
                    if compact { XCTAssertEqual(collapsed, 30, accuracy: 1) }
                    ProfileExpansionSettings.toggle(heading.profileID, defaults: defaults)
                    XCTAssertTrue(defaults.bool(forKey: key))
                    let expanded = height(compact: compact, theme: theme, width: width, localMode: localMode)
                    XCTAssertGreaterThan(expanded, collapsed + 40)
                    ProfileExpansionSettings.toggle(heading.profileID, defaults: defaults)
                    XCTAssertEqual(height(compact: compact, theme: theme, width: width, localMode: localMode), collapsed, accuracy: 1)
                    }
                }
            }
        }
    }
    @MainActor
    func testSingleConversationStandardPixelsAreUnchanged() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let peer = try XCTUnwrap(fixture().first { $0.id == "aa1" })
        let local = goldenNativeSession(peer)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func pixels<V: View>(_ content: V, width: CGFloat) throws -> Data {
            let host = NSHostingView(rootView: content.frame(width:width).fixedSize(horizontal:false,vertical:true)
                .themeRoot(brand:.visualizer,theme:.standard,crtSweepEnabled:false,allowsSweep:false))
            let window = NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:400),styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            defer { window.contentView=nil; window.close() }
            window.contentView=host; host.layoutSubtreeIfNeeded(); host.setFrameSize(host.fittingSize); host.layoutSubtreeIfNeeded()
            let bitmap=try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
            host.cacheDisplay(in:host.bounds,to:bitmap)
            return Data(bytes:try XCTUnwrap(bitmap.bitmapData),count:bitmap.bytesPerRow*bitmap.pixelsHigh)
        }
        for width: CGFloat in [480,640] {
            let compact = CompactSessionRowView(session:local)
            let compactGroup = HermesProfileSection(heading:nil, summary:{ _ in EmptyView() }) { compact }
            XCTAssertEqual(try pixels(compact,width:width),try pixels(compactGroup,width:width))
            let wide = DetailSessionRowView(session:local,navigation:NavigationState())
            let wideGroup = HermesProfileSection(heading:nil, summary:{ _ in EmptyView() }) { wide }
            XCTAssertEqual(try pixels(wide,width:width),try pixels(wideGroup,width:width))
            let remote = CompactPeerSessionRowView(session:peer,now:now,peerLabel:"Fixture")
            let remoteGroup = HermesProfileSection(heading:nil,summary:{ _ in EmptyView() }) { remote }
            XCTAssertEqual(try pixels(remote,width:width),try pixels(remoteGroup,width:width))
        }
    }

}
