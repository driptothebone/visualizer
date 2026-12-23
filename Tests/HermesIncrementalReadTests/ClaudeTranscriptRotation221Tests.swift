import ClaudeVisualizerCore
import Foundation
import XCTest

final class ClaudeTranscriptRotation221Tests: XCTestCase {
    private typealias Resolver = EffectiveSessionResolver

    private func resolve(_ launcher: String?, header: String?, newer: [String?]) -> Resolver.Resolution {
        let now = Date()
        let original = now.addingTimeInterval(-300)
        var files = [Resolver.Candidate(sessionId: "own", modDate: original, entrypoint: header)]
        for (index, entrypoint) in newer.enumerated() {
            files.append(.init(sessionId: "run-\(index)", modDate: now.addingTimeInterval(Double(index - 20)),
                               entrypoint: entrypoint))
        }
        return Resolver.resolve(.init(parentSessionId: "own", parentEntrypoint: launcher, parentModDate: original,
                                      candidates: files, registeredOtherSessionIds: [], now: now))
    }

    func testT3RegistrationStaysWithItsOwnRunEvenIfAnotherTranscriptIsNewer() {
        XCTAssertFalse(ScannerDecisionRules.runFollowsTranscriptRotation(cwd: "/project", entrypoint: "t3-code"))
        for next in ["t3-code", "cli", "sdk-cli", nil] {
            XCTAssertEqual(resolve("t3-code", header: nil, newer: [next]), .keepParent)
        }
        // An older registration may be missing its launcher even when its file has one.
        XCTAssertEqual(resolve(nil, header: "t3-code", newer: ["cli"]), .keepParent)
    }

    func testOtherLaunchersSkipClosedT3RunsAndStillFindTheirOwnRotations() {
        XCTAssertEqual(resolve("sdk-cli", header: "sdk-cli", newer: ["t3-code"]), .keepParent)
        XCTAssertEqual(resolve("sdk-cli", header: nil, newer: ["sdk-cli", "t3-code"]), .swapTo(sessionId: "run-0"))
        XCTAssertEqual(resolve("cli", header: "cli", newer: ["cli", "t3-code"]), .swapTo(sessionId: "run-0"))
    }
}
