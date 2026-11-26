import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// The control socket answers the existing key, network, status, doctor and
/// version commands, so the existing `visualizer` tool manages the
/// collector; everything else is refused plainly, never half-done.
final class CollectorControlTests: XCTestCase {
    private var harness: DaemonHarness!

    override func tearDown() {
        harness?.close()
        harness = nil
    }

    func testVersionDoctorAndStatus() throws {
        harness = try DaemonHarness()
        let version = harness.cli(["version"])
        XCTAssertEqual(version.exit, .ok)
        XCTAssertEqual((version.result["app"] as? [String: Any])?["version"] as? String, "visualizer-collector \(CollectorDaemon.version)")

        let doctor = harness.cli(["doctor"])
        let ids = (doctor.result["checks"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        for id in ["listeners.other-mac", "keys.peer", "collector.readers"] {
            XCTAssertTrue(ids.contains(id), "doctor reports \(id): \(ids)")
        }

        // Sessions are counted (every reader read); usage is not kept here,
        // so the answer is partial, never a zero.
        let status = harness.cli(["status"])
        XCTAssertEqual(status.exit, .partial)
        XCTAssertEqual((status.result["sessions"] as? [String: Any])?["total"] as? Int, 1)
        XCTAssertEqual((status.result["sessions"] as? [String: Any])?["working"] as? Int, 1)
        XCTAssertTrue((status.result["usage"] as? [String: Any])?["today"] is NSNull)
        XCTAssertEqual((status.result["listeners"] as? [[String: Any]])?.map { $0["name"] as? String }, ["otherMac"])
        XCTAssertEqual((status.result["keys"] as? [String: Any])?["peer"] as? Int, 0)
    }

    func testStatusWithheldWhenAReaderFailed() throws {
        harness = try DaemonHarness(collectors: [FakeCollector(provider: "codex", sessions: [DaemonHarness.session]),
                                                 FakeCollector(provider: "claude", fails: true)])
        let status = harness.cli(["status"])
        XCTAssertEqual(status.exit, .partial)
        XCTAssertTrue(status.result["sessions"] is NSNull, "a partial pass has no session total")
        XCTAssertTrue((status.result["sessionsUnavailableReason"] as? String ?? "").contains("claude"))
        let doctor = harness.cli(["doctor"])
        let readers = (doctor.result["checks"] as? [[String: Any]] ?? []).first { $0["id"] as? String == "collector.readers" }
        XCTAssertEqual(readers?["status"] as? String, "warning")
    }

    func testKeysAreManagedOverTheSocket() throws {
        harness = try DaemonHarness()
        let secret = harness.createPeerKey("desk")
        var list = harness.cli(["keys", "list"])
        XCTAssertEqual((list.result["keys"] as? [[String: Any]])?.map { $0["name"] as? String }, ["desk"])
        XCTAssertFalse(String(describing: list.object).contains(secret), "a listing never shows a secret")
        XCTAssertEqual(harness.cli(["keys", "rename", "desk", "office-mac"]).exit, .ok)
        XCTAssertEqual(harness.cli(["keys", "revoke", "office-mac"]).exit, .refused, "revoking needs --yes")
        XCTAssertEqual(harness.cli(["keys", "revoke", "office-mac", "--yes"]).exit, .ok)
        list = harness.cli(["keys", "list"])
        XCTAssertEqual((list.result["keys"] as? [[String: Any]])?.count, 0)

        let dashboard = harness.cli(["keys", "create", "phone", "--scope", "dashboard", "--yes"])
        XCTAssertEqual(dashboard.exit, .usage, "the collector runs no web dashboard, so it makes no dashboard key")
        XCTAssertNil(dashboard.result["secret"])

        // On disk: a salted HMAC only, never the secret.
        harness.daemon.keyStore.flush()
        let file = try String(contentsOf: harness.dataFolder.appendingPathComponent(AccessKeyStore.fileName), encoding: .utf8)
        XCTAssertFalse(file.contains(secret))
    }

    func testCommandsTheCollectorDoesNotRunAreRefused() throws {
        harness = try DaemonHarness()
        for words in [["network", "dashboard", "on", "--yes"], ["network", "other-mac", "on", "--yes"],
                      ["settings", "set", "display.theme", "standard"], ["sessions"], ["peer", "status"]] {
            let answer = harness.cli(words)
            XCTAssertEqual(answer.exit, .unavailable, "\(words.joined(separator: " ")) is refused")
            XCTAssertEqual(answer.errorCode, CollectorRouter.unavailableCode, "\(words.joined(separator: " "))")
        }
        XCTAssertEqual(harness.cli(["settings", "get", "no.such.setting"]).exit, .notFound)
        let list = harness.cli(["settings", "list", "--page", "network"])
        XCTAssertEqual((list.result["settings"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, CollectorSettings.ids)
    }

    func testOneCollectorPerDataFolder() throws {
        harness = try DaemonHarness()
        let second = try CollectorDaemon(.init(dataDirectory: harness.dataFolder, peerPort: 0, machineName: nil,
                                               collectors: [], processes: FixedProcessTable([]), interfaceAddresses: { [] }))
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual((error as? CollectorDaemon.StartError)?.message,
                           "another visualizer-collector is already running on this data folder")
        }
        XCTAssertFalse(second.keyStore.isAvailable, "the second copy cannot change the key list")
        second.keyStore.close()
        XCTAssertEqual(harness.cli(["version"]).exit, .ok, "the first copy keeps answering")
        XCTAssertNotNil(harness.get(), "and keeps its state file")
    }

    func testStopRemovesTheSocketAndReleasesTheKeyList() throws {
        harness = try DaemonHarness()
        let socket = harness.daemon.socketURL
        harness.daemon.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path), "a stopped collector leaves no socket")
        let reopened = AccessKeyStore(directory: harness.dataFolder)
        XCTAssertTrue(reopened.isAvailable, "the key list's lock is released")
        reopened.close()
        try harness.start()
    }
}
