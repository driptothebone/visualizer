@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// #178 and #179: two live rows never share a visible name on a Linux
/// machine either, and a Codex agent nobody read usage for is unknown.
final class LinuxSameNames178Tests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_790_000_000)

    private func row(_ provider: String, _ id: String, _ name: String?, _ second: Double?, status: String = "working",
                     t3: Bool = false) -> CollectorSession {
        var row = CollectorSession(id: id, provider: provider, displayName: name, role: "session", status: status,
                                   operationalState: status == "working" ? "working" : "free",
                                   timestamps: CollectorTimestamps(startedAt: second.map { Self.start.addingTimeInterval($0) }))
        if t3 { row.displayNameSource = "t3" }
        return row
    }

    private func state(_ rows: [CollectorSession]) -> CollectorState {
        CollectorState(machineName: "Fixture", generatedAt: Self.start, sessions: rows)
    }

    private func names(_ rows: [CollectorSession]) -> [String: String?] {
        Dictionary(uniqueKeysWithValues: state(rows).liveSessions.map { ("\($0.provider):\($0.id)", $0.displayName) })
    }

    func testTheLaterRowOfAnyToolIsNumberedInTheMacsOrder() {
        let rows = [row("claude", "same", "visualizer", 20), row("codex", "same", "Visualizer ", 10),
                    row("opencode", "undated", "visualizer", nil), row("claude", "other", "parser", 0)]
        let expected: [String: String?] = ["codex:same": "Visualizer ", "claude:same": "visualizer 2",
                                           "opencode:undated": "visualizer 3", "claude:other": "parser"]
        XCTAssertEqual(names(rows), expected)
        XCTAssertEqual(names(rows.reversed()), expected, "the order the tools were read in does not matter")
        // Equal start times: the tool and id decide.
        XCTAssertEqual(names([row("codex", "a", "x", 0), row("claude", "b", "x", 0)]), ["claude:b": "x", "codex:a": "x 2"])
    }

    func testExactT3TitlesEndedRowsAndHermesNamesAreLeftAlone() {
        XCTAssertEqual(names([row("claude", "a", "Thread", 0, t3: true), row("codex", "b", "Thread", 1, t3: true),
                              row("codex", "c", "Thread", 2)]),
                       ["claude:a": "Thread", "codex:b": "Thread", "codex:c": "Thread"])
        XCTAssertEqual(names([row("claude", "ended", "x", 0, status: "dead"), row("claude", "live", "x", 1)]),
                       ["claude:live": "x"], "a row nobody sees takes no number")
        var hidden = row("opencode", "a", "Session", 0), hiddenToo = row("opencode", "b", "Session", 1)
        hidden.hidesProviderTitle = true
        hiddenToo.hidesProviderTitle = true
        XCTAssertEqual(names([hidden, hiddenToo]), ["opencode:a": "Session", "opencode:b": "Session"])
        XCTAssertEqual(names([row("claude", "a", "Profile", 0), row("hermes", "h", "Profile", 1), row("codex", "c", "Profile", 2)]),
                       ["claude:a": "Profile", "hermes:h": "Profile", "codex:c": "Profile 3"],
                       "Hermes numbers its own conversations")
    }

    func testANumberIsWorkedOutPerDocumentAndNeverKept() throws {
        let first = row("claude", "a", "visualizer", 0), second = row("codex", "b", "visualizer", 1)
        let both = state([first, second])
        XCTAssertEqual(both.sessions.map(\.displayName), ["visualizer", "visualizer"], "the rows keep the names as read")
        XCTAssertEqual(state(both.sessions).liveSessions.map(\.displayName), ["visualizer", "visualizer 2"])
        XCTAssertEqual(state([second]).liveSessions.map(\.displayName), ["visualizer"], "the number goes with the other row")
    }

    func testAPeerSeesTheNumberOnlyWhileNamesAreShared() throws {
        let raw = try state([row("claude", "a", "private-project", 0), row("codex", "b", "private-project", 1)]).encoded()
        let shared = try PeerState.decode(NetworkStateProjection.encode(raw, keepDisplayNames: true, platform: "linux"))
        XCTAssertEqual(shared.sessions.map(\.name), ["private-project", "private-project 2"])
        XCTAssertEqual(PeerBlobFeed.sessions(from: shared).compactMap(\.displayName).sorted(), ["private-project", "private-project 2"],
                       "a reader does not number a numbered name again")
        let off = try NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")
        XCTAssertFalse(String(decoding: off, as: UTF8.self).contains("private-project"))
        XCTAssertEqual(try PeerState.decode(off).sessions.map(\.name), ["Claude session", "Codex session"])
    }

    func testAnAgentWithoutAReadingIsUnknownToAPeerAndAMeasuredZeroIsZero() throws {
        func agent(_ id: String, read: Bool) -> CollectorSession {
            let info = SubagentInfo(id: id, displayName: id, description: "", subagentType: "explorer", model: "gpt-5.5",
                                    tokenCount: 0, estimatedCostUSD: 0, isActive: true, startDate: nil,
                                    lastActiveDate: nil, didComplete: false, usageWasRead: read)
            XCTAssertEqual(info.readTokenCount, read ? 0 : nil)
            return TranscriptRowRules.childRow(info, provider: "codex", usageWasRead: info.usageWasRead) { _ in true }
        }
        var root = row("codex", "root", "x", 0)
        root.children = [agent("unread", read: false), agent("zero", read: true)]
        let wire = try NetworkStateProjection.encode(state([root]).encoded(), keepDisplayNames: true, platform: "linux")
        let children = try XCTUnwrap(PeerState.decode(wire).sessions.first?.children)
        XCTAssertEqual(children.map(\.displayName), ["unread", "zero"])
        XCTAssertEqual(children.map { $0.tokens?.total }, [nil, 0])
    }
}
