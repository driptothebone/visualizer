import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class PeerSessionViewTests: XCTestCase {
    @MainActor
    private func pixels(_ session: PeerSession, toolsExpanded: Bool = false) throws -> Data {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let view = PeerSessionRowView(session: session, now: Date(timeIntervalSince1970: 1_790_000_000),
                                      peerLabel: "Fixture Mac", initiallyExpanded: true,
                                      agentsInitiallyExpanded: true, toolsInitiallyExpanded: toolsExpanded)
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
        for row in 0..<bitmap.pixelsHigh {
            result.append(bytes.advanced(by: row * bitmap.bytesPerRow),
                          count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
        }
        XCTAssertGreaterThan(Set(result).count, 1, "fixture must render content, not an empty buffer")
        return result
    }

    @MainActor
    func testExpandedRemoteChildActuallyRendersItsModel() throws {
        func session(_ model: String) -> PeerSession {
            let child = PeerChild(id: "fixture-child", displayName: "Fixture helper", role: "agent",
                                  status: "dead", model: model)
            return PeerSession(id: "fixture-parent", provider: "hermes", displayName: "Fixture parent",
                               role: "session", status: "available", children: [child])
        }
        let alpha = try pixels(session("fixture-model-alpha"))
        let repeatedAlpha = try pixels(session("fixture-model-alpha"))
        let beta = try pixels(session("fixture-model-beta"))
        XCTAssertTrue(alpha == repeatedAlpha, "unchanged model renders deterministically")
        XCTAssertFalse(alpha == beta, "changing the exported child model must change the real rendered row")
    }

    @MainActor
    func testRemoteToolBreakdownActuallyRendersToolNames() throws {
        func session(_ tool: String) -> PeerSession {
            PeerSession(id: "fixture-tools", provider: "hermes", displayName: "Fixture tools",
                        role: "session", status: "available", toolCounts: [tool: 12], toolCallCount: 12)
        }
        let bash = try pixels(session("Bash"), toolsExpanded: true)
        let repeatedBash = try pixels(session("Bash"), toolsExpanded: true)
        let read = try pixels(session("Read"), toolsExpanded: true)
        XCTAssertTrue(bash == repeatedBash, "unchanged tool detail renders deterministically")
        XCTAssertFalse(bash == read, "tool names must appear, not just identical aggregate-call footers")
    }

    @MainActor
    func testExpandedRemoteChildRendersItsOwnCallsAndTokens() throws {
        func session(calls: Int, tokens: Int) throws -> PeerSession {
            let payload: [String: Any] = ["id": "fixture-stats-root", "provider": "hermes", "toolCallCount": 10,
                "children": [["id": "fixture-stats-child", "displayName": "Fixture helper", "status": "dead",
                              "toolCallCount": calls, "tokens": ["total": tokens]]]]
            return try JSONDecoder().decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        let baseline = try pixels(session(calls: 9, tokens: 128))
        XCTAssertTrue(baseline == (try pixels(session(calls: 9, tokens: 128))), "same child stats render deterministically")
        XCTAssertFalse(baseline == (try pixels(session(calls: 12, tokens: 128))), "child call count must actually render")
        XCTAssertFalse(baseline == (try pixels(session(calls: 9, tokens: 256))), "child token count must actually render")
    }

    @MainActor
    func testOpeningRemoteParentDoesNotExpandEveryChildRow() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let children = (1...30).map {
            PeerChild(id: "fixture-child-\($0)", displayName: "Fixture helper \($0)",
                      role: "agent", status: "dead", model: "fixture-child-model")
        }
        func measuredHeight(_ children: [PeerChild]) -> CGFloat {
            let session = PeerSession(id: "fixture-parent", provider: "hermes", displayName: "Fixture parent",
                                      role: "session", status: "available", model: "fixture-model",
                                      toolCallCount: 12, children: children)
            let view = PeerSessionRowView(session: session, now: Date(timeIntervalSince1970: 1_790_000_000),
                                          peerLabel: "Fixture Mac", initiallyExpanded: true)
                .frame(width: 620).fixedSize(horizontal: false, vertical: true)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 620, height: 1600)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let withoutChildren = measuredHeight([])
        let withChildren = measuredHeight(children)
        XCTAssertGreaterThan(withChildren, 0)
        XCTAssertLessThan(withChildren - withoutChildren, 64,
                          "Remote agents must have their own collapsed disclosure, matching local rows")
    }
}
