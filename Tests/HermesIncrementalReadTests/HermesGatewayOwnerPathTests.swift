import Foundation
import XCTest
import VisualizerTestSupport
@testable import ClaudeVisualizerCore

/// #206: a live gateway proves its admissions only when the home it reports
/// is the profile's home. Hermes reports the physical path (Python's
/// `resolve`), however Visualizer happens to spell the same folder.
final class HermesGatewayOwnerPathTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        // On a Mac this folder is `/private/tmp`, reached through the `/tmp`
        // alias: the prefix Foundation drops when it resolves a path.
        root = URL(fileURLWithPath: "/tmp/vz206-owner-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    /// Every spelling of `folder` a scan can start from.
    private func spellings(of folder: URL) throws -> [URL] {
        let physical = try XCTUnwrap(VisualizerCLILocal.physicalPath(folder))
        let link = root.appendingPathComponent("link-\(UUID().uuidString.prefix(4))")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: folder.path)
        return [folder, URL(fileURLWithPath: physical), link]
    }

    private func owner(_ peer: HermesIdentifyFixture, home: URL) throws -> HermesGatewayOwner? {
        let data = try JSONSerialization.data(withJSONObject: [
            "kind": "hermes-gateway", "pid": peer.pid, "start_time": peer.startTime, "hermes_home": home.path])
        let lock = try XCTUnwrap(HermesSessionRules.parseGatewayLock(data))
        // A loaded machine can answer after the reply deadline.
        for _ in 0..<5 {
            var probe = HermesGatewayOwner.Probe(root: root)
            if let owner = probe.owner(of: lock, profileHome: home) { return owner }
        }
        return nil
    }

    private func assertOwned(home: URL) throws {
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let peer = try HermesIdentifyFixture(home: home, instanceID: "boot", epoch: 9, served: [home])
        defer { peer.stop() }
        for spelling in try spellings(of: home) {
            let owner = try XCTUnwrap(try owner(peer, home: spelling), "no identify reply accepted for \(spelling.path)")
            XCTAssertTrue(owner.owns(profileHome: spelling, instanceID: "boot", epoch: 9), spelling.path)
            XCTAssertFalse(owner.owns(profileHome: spelling, instanceID: "boot", epoch: 8), "a stale epoch stays refused")
            XCTAssertFalse(owner.owns(profileHome: other, instanceID: "boot", epoch: 9), "another home stays refused")
        }
    }

    func testOwnerIsProvenHoweverTheHomeIsSpelled() throws {
        try assertOwned(home: root.appendingPathComponent("profiles/fixture"))
    }

    /// A long home is reached through `gateway.sock.path`, whose folder name
    /// hashes the physical home.
    func testOwnerIsProvenThroughTheShortSocketOfALongHome() throws {
        let home = root.appendingPathComponent("profiles/" + String(repeating: "long-", count: 20))
        try assertOwned(home: home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("gateway.sock").path))
    }
}
