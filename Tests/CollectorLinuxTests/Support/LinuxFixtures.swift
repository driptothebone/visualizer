import ClaudeVisualizerCore
import Foundation
import XCTest

/// Paths to the shared fixtures and private temporary folders for the tests.
/// Nothing here touches a real data folder: every test works in its own
/// folder under the system temporary directory and removes it.
enum LinuxFixtures {
    /// `Tests/Fixtures/linux-collector` in this checkout.
    static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Support
        .deletingLastPathComponent()   // CollectorLinuxTests
        .deletingLastPathComponent()   // Tests
        .appendingPathComponent("Fixtures/linux-collector", isDirectory: true)

    static var collectorState: URL { root.appendingPathComponent("collector-state.json") }
    static var macMade: URL { root.appendingPathComponent("mac-made", isDirectory: true) }

    /// A Mac-made fixture, or a test failure that says how to make it.
    static func macMadeData(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        let url = macMade.appendingPathComponent(name)
        guard let data = FileManager.default.contents(atPath: url.path) else {
            XCTFail("Mac-made fixture \(name) is missing: run scripts/make-linux-collector-mac-fixtures.sh on the Mac and commit Tests/Fixtures/linux-collector/mac-made/.",
                    file: file, line: line)
            throw CocoaError(.fileNoSuchFile)
        }
        return data
    }

    /// A new 0700 folder of this test's own. `SecureDirectory` (and so the
    /// key list) refuses a folder with a group- or world-writable ancestor,
    /// so a temporary directory like that fails here with the reason, not
    /// later as an unexplained `storeUnavailable`.
    static func temporaryFolder(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("visualizer-collector-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            _ = try SecureDirectory(url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            XCTFail("The temporary directory \(url.deletingLastPathComponent().path) has a group- or world-writable ancestor, which SecureDirectory refuses by design. Run with TMPDIR=/tmp.",
                    file: file, line: line)
            throw error
        }
        return url
    }

    static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func jsonObject(_ data: Data) throws -> NSDictionary {
        guard let object = try JSONSerialization.jsonObject(with: data) as? NSDictionary else {
            throw CocoaError(.coderReadCorrupt)
        }
        return object
    }
}
