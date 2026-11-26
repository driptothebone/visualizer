import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// P6 end to end on the Mac: the shared golden Linux session
/// (`Tests/Fixtures/linux-collector/collector-state.json`) projected as the
/// Linux collector's listener serves it, decoded by the Mac's Other Mac
/// client, then drawn by the real peer row. Machine, tool, model and backend
/// must arrive as four separate values; a row without a backend stays unknown.
/// The Linux half of the chain (and the web re-export) is
/// `CollectorLinuxTests/LinuxPeerDisplayTests`.
final class LinuxPeerRowTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/linux-collector/collector-state.json")

    /// The document as the collector serves it. On the Mac the projection's
    /// own platform is nil, so the test names the collector's side.
    private func linuxPeer(_ edit: (inout [String: Any]) -> Void = { _ in }) throws -> PeerState {
        var document = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as? [String: Any])
        edit(&document)
        let raw = try JSONSerialization.data(withJSONObject: document)
        return try PeerState.decode(try NetworkStateProjection.encode(raw, platform: "linux"))
    }

    private func row(_ state: PeerState, provider: String) throws -> PeerSession {
        try XCTUnwrap(state.sessions.first { $0.provider == provider })
    }

    /// The label rule `PeerStateClient.displayLabel` applies.
    private func label(_ state: PeerState, localName: String = "") -> String {
        PeerMachineName.sanitized(localName) ?? state.reportedMachineLabel ?? "Other machine"
    }

    @MainActor
    private func pixels(_ session: PeerSession, peerLabel: String) throws -> Data {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let view = PeerSessionRowView(session: session, now: Date(timeIntervalSince1970: 1_794_470_400),
                                      peerLabel: peerLabel, initiallyExpanded: true)
            .frame(width: 620).fixedSize(horizontal: false, vertical: true)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        var result = Data()
        for line in 0..<bitmap.pixelsHigh {
            result.append(bytes.advanced(by: line * bitmap.bytesPerRow),
                          count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
        }
        XCTAssertGreaterThan(Set(result).count, 1, "fixture must render content, not an empty buffer")
        return result
    }

    func testGoldenLinuxSessionArrivesAsFourDistinctValues() throws {
        let state = try linuxPeer()
        let session = try row(state, provider: "hermes")
        let values = [label(state), session.provider, session.model, session.backendProvider].compactMap { $0 }
        XCTAssertEqual(values, ["linux-fixture", "hermes", "fixture-model-alpha", "fixture-backend-beta"])
        XCTAssertEqual(Set(values).count, 4)
        XCTAssertEqual(session.route, "Fixture Route")
        XCTAssertEqual(label(state, localName: "Fixture Linux"), "Fixture Linux", "this Mac's own name for the peer wins")
    }

    func testRowWithoutBackendStaysUnknown() throws {
        let unknown = try row(try linuxPeer(), provider: "opencode")
        XCTAssertNil(unknown.backendProvider, "no fallback to the tool or the model")
        XCTAssertEqual(unknown.model, "fixture-model-gamma")
    }

    /// A Mac peer (its listener has no platform) keeps the neutral label.
    func testMacPeerKeepsTheNeutralLabel() throws {
        let raw = try Data(contentsOf: Self.fixture)
        let state = try PeerState.decode(try NetworkStateProjection.encode(raw))
        XCTAssertNil(state.platform)
        XCTAssertEqual(state.machineName, "Other Mac", "the wire label is unchanged")
        XCTAssertEqual(label(state), "Other machine", "#138: shown neutral, never Other Mac")
    }

    @MainActor
    func testPeerRowActuallyRendersTheBackendAndRoute() throws {
        let state = try linuxPeer()
        let session = try row(state, provider: "hermes")
        let baseline = try pixels(session, peerLabel: label(state))
        XCTAssertTrue(baseline == (try pixels(session, peerLabel: label(state))), "renders deterministically")

        var otherBackend = session
        otherBackend.backendProvider = "fixture-backend-epsilon"
        XCTAssertFalse(baseline == (try pixels(otherBackend, peerLabel: label(state))), "the backend is drawn")
        var noBackend = session
        noBackend.backendProvider = nil
        XCTAssertFalse(baseline == (try pixels(noBackend, peerLabel: label(state))), "an unknown backend draws no line")
        var otherRoute = session
        otherRoute.route = "Fixture Other Route"
        XCTAssertFalse(baseline == (try pixels(otherRoute, peerLabel: label(state))), "the route is drawn")
        XCTAssertFalse(baseline == (try pixels(session, peerLabel: "Other Mac")), "the machine label is drawn")
    }

    /// Mac control (review pass 1): a Mac peer's row never draws the Linux
    /// lines, even if its document carries a backend or a route. It draws
    /// exactly what the same row without them draws.
    @MainActor
    func testMacPeerRowDrawsNoBackendOrRouteLines() throws {
        let raw = try Data(contentsOf: Self.fixture)
        let mac = try PeerState.decode(try NetworkStateProjection.encode(raw, platform: nil))
        var withFields = try row(mac, provider: "hermes")
        XCTAssertFalse(withFields.onLinuxPeer)
        withFields.backendProvider = "fixture-backend-beta"
        withFields.route = "Fixture Route"
        var without = withFields
        without.backendProvider = nil
        without.route = nil
        XCTAssertTrue((try pixels(withFields, peerLabel: "Other Mac")) == (try pixels(without, peerLabel: "Other Mac")))
    }

    /// The unknown-backend row draws exactly what an older peer row without
    /// the P6 fields draws: nothing is filled in.
    @MainActor
    func testUnknownBackendRowDrawsLikeAnOlderPeerRow() throws {
        let state = try linuxPeer()
        let unknown = try row(state, provider: "opencode")
        let older = try linuxPeer { document in
            document["sessions"] = (document["sessions"] as? [[String: Any]] ?? []).map { row in
                row.filter { !["backendProvider", "route", "routing"].contains($0.key) }
            }
        }
        let olderRow = try row(older, provider: "opencode")
        XCTAssertTrue((try pixels(unknown, peerLabel: "linux-fixture")) == (try pixels(olderRow, peerLabel: "linux-fixture")))
    }
}
