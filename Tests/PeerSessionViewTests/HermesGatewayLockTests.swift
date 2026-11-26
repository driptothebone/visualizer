import Foundation
import XCTest
import ClaudeVisualizerCore

/// 1.5.2: the shared fleet launcher runs ONE gateway for many profiles with no
/// `--profile` on its command line. Command-line discovery found no gateway,
/// so routed chats read as offline (grey). Each profile's gateway.lock is the
/// evidence; it must still reject reused PIDs and foreign homes.
final class HermesGatewayLockTests: XCTestCase {
    private let lockJSON = #"{"pid": 94557, "kind": "hermes-gateway", "argv": ["/x/hermes_cli/main.py", "gateway", "run", "--external-supervisor"], "start_time": 179354213806, "hermes_home": "/Users/example/.hermes/profiles/alpha"}"#

    func testSharedLauncherLockParses() throws {
        let lock = try XCTUnwrap(HermesSessionRules.parseGatewayLock(Data(lockJSON.utf8)))
        XCTAssertEqual(lock.pid, 94557)
        XCTAssertEqual(lock.startedAt, 1_793_542_138.06, accuracy: 0.001)
        XCTAssertEqual(lock.hermesHome, "/Users/example/.hermes/profiles/alpha")
    }

    func testMalformedOrForeignLocksAreRejected() {
        XCTAssertNil(HermesSessionRules.parseGatewayLock(Data("not json".utf8)))
        XCTAssertNil(HermesSessionRules.parseGatewayLock(Data(lockJSON.replacingOccurrences(of: "hermes-gateway", with: "other").utf8)))
        XCTAssertNil(HermesSessionRules.parseGatewayLock(Data(lockJSON.replacingOccurrences(of: "\"/Users/example", with: "\"relative").utf8)))
        XCTAssertNil(HermesSessionRules.parseGatewayLock(Data(lockJSON.replacingOccurrences(of: "94557", with: "-1").utf8)))
    }

    func testLiveOnlyForSameProcessAndOwnHome() throws {
        let lock = try XCTUnwrap(HermesSessionRules.parseGatewayLock(Data(lockJSON.utf8)))
        let home = "/Users/example/.hermes/profiles/alpha"
        let python = "/opt/runtime/bin/python3.14"
        XCTAssertTrue(HermesSessionRules.gatewayLockIsLive(lock, profileHome: home,
            processStartedAt: 1_793_542_138.4, processExecutablePath: python))
        // PID reused by a later process.
        XCTAssertFalse(HermesSessionRules.gatewayLockIsLive(lock, profileHome: home,
            processStartedAt: 1_793_600_000, processExecutablePath: python))
        // Process gone.
        XCTAssertFalse(HermesSessionRules.gatewayLockIsLive(lock, profileHome: home,
            processStartedAt: nil, processExecutablePath: nil))
        // Not a Python gateway.
        XCTAssertFalse(HermesSessionRules.gatewayLockIsLive(lock, profileHome: home,
            processStartedAt: 1_793_542_138.4, processExecutablePath: "/usr/bin/sleep"))
        // A lock copied into another profile does not make that profile live.
        XCTAssertFalse(HermesSessionRules.gatewayLockIsLive(lock, profileHome: "/Users/example/.hermes/profiles/beta",
            processStartedAt: 1_793_542_138.4, processExecutablePath: python))
    }
}
