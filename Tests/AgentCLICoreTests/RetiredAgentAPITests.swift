import Foundation
import XCTest
@testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #192: the read-only HTTP agent API is retired. Its switch, its key scope,
/// its price-list switch and its CLI name are gone; what an older version
/// stored is ignored and cleaned, and keys that carried the old scope keep
/// working for the listeners that remain.
final class RetiredAgentAPITests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("vz192-api-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testTheSwitchesAndTheScopeAreGone() {
        XCTAssertNil(SettingsCatalog.spec("network.agent-api"))
        XCTAssertNil(SettingsCatalog.spec("pricing.share-with-agent-api"))
        XCTAssertFalse(SettingsCatalog.all.contains { $0.description.contains("agent API") || $0.title.contains("agent API") })
        XCTAssertEqual(AccessKeyScope.allCases.map(\.rawValue), ["dashboard", "peer"])
        XCTAssertNil(AccessKeyScope.parse("api-read"))
        XCTAssertNil(AccessKeyScope.parse("api"))
        XCTAssertFalse(VisualizerCommands.all.contains { $0.words.contains("agent-api") || $0.fixedArgs["id"] == "network.agent-api" })
        let listeners = VisualizerCommands.all.first { $0.id == "access-log.list" }?.options.first { $0.name == "listener" }?.choices
        XCTAssertEqual(listeners, ["dashboard", "peer"])
    }

    func testTheCLIRefusesTheOldSpellings() {
        XCTAssertEqual(exitCode(of: ["settings", "set", "network.agent-api", "on"]), .notFound)
        XCTAssertEqual(exitCode(of: ["settings", "set", "pricing.share-with-agent-api", "off"]), .notFound)
        XCTAssertEqual(exitCode(of: ["network", "agent-api", "on"]), .usage)
        XCTAssertEqual(exitCode(of: ["keys", "create", "scripts", "--scope", "api-read", "--yes"]), .usage)
        XCTAssertEqual(exitCode(of: ["overview"]), .usage, "the old visualizer-api-only command is gone")
    }

    private func exitCode(of words: [String]) -> VisualizerExit {
        if case .failure(let error, _, _) = VisualizerCLIParser.parse(words + ["--json"]) { return error.failure.exit }
        return .ok
    }

    func testAStoredOnIsIgnoredAndCleaned() throws {
        try IsolatedDefaults.with("vz192-retired") { defaults in
            defaults.set(true, forKey: "serviceReadOnlyAPIEnabled")
            defaults.set(false, forKey: "pricingShareWithAPI")
            defaults.set(true, forKey: "serviceBlobWorldEnabled")
            RetiredSettings.clean(defaults)
            XCTAssertNil(defaults.object(forKey: "serviceReadOnlyAPIEnabled"))
            XCTAssertNil(defaults.object(forKey: "pricingShareWithAPI"))
            XCTAssertEqual(defaults.object(forKey: "serviceBlobWorldEnabled") as? Bool, true, "other settings stay")
        }
    }

    func testKeysWithTheOldScopeLoadWithoutIt() throws {
        let store = AccessKeyStore(directory: folder)
        XCTAssertTrue(store.isAvailable)
        let both = try store.create(name: "laptop", scopes: [.dashboard], expiresAt: nil)
        let only = try store.create(name: "scripts", scopes: [.peer], expiresAt: nil)
        store.flush()
        store.close()

        // Write what 1.5.28 would have: one key with the old scope added, one
        // with nothing but the old scope.
        let file = folder.appendingPathComponent(AccessKeyStore.fileName)
        var document = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var keys = try XCTUnwrap(document["keys"] as? [[String: Any]])
        for index in keys.indices {
            if keys[index]["name"] as? String == "laptop" { keys[index]["scopes"] = ["dashboard", "api-read"] }
            if keys[index]["name"] as? String == "scripts" { keys[index]["scopes"] = ["api-read"] }
        }
        document["keys"] = keys
        try JSONSerialization.data(withJSONObject: document).write(to: file)

        let reopened = AccessKeyStore(directory: folder)
        defer { reopened.close() }
        XCTAssertTrue(reopened.isAvailable, "the list is not set aside")
        XCTAssertNil(reopened.recoveryNote)
        let listed = reopened.list(includeRevoked: true)
        XCTAssertEqual(listed.map(\.name), ["laptop"], "a key that only opened the agent API is dropped")
        XCTAssertEqual(listed.first?.scopes, [.dashboard])
        XCTAssertEqual(reopened.verify(both.secret, scope: .dashboard).keyName, "laptop")
        XCTAssertNil(reopened.verify(only.secret, scope: .peer).identity)

        // Any OTHER unknown scope still fails the read closed, as before.
        reopened.close()
        var tampered = document
        var tamperedKeys = keys
        tamperedKeys[0]["scopes"] = ["dashboard", "admin"]
        tampered["keys"] = tamperedKeys
        try JSONSerialization.data(withJSONObject: tampered).write(to: file)
        let strict = AccessKeyStore(directory: folder)
        defer { strict.close() }
        XCTAssertTrue(strict.list(includeRevoked: true).isEmpty, "an unknown scope is not quietly accepted")
    }

    func testOldAccessLogEventsOfTheAPIAreDropped() throws {
        let file = folder.appendingPathComponent("events.json")
        let events: [[String: Any]] = [
            ["time": 800_000_000.0, "listener": "api", "networkKind": "loopback", "client": "127.0.0.1",
             "route": "request", "status": 200, "count": 1],
            ["time": 800_000_001.0, "listener": "dashboard", "networkKind": "loopback", "client": "127.0.0.1",
             "route": "page", "status": 200, "count": 1],
        ]
        try JSONSerialization.data(withJSONObject: events).write(to: file)
        let log = ServerAccessLog(url: file)
        XCTAssertEqual(log.recent().map(\.listener), ["dashboard"])
    }

    /// Nothing in the app or Core serves the retired port any more: no
    /// listener type, no coordinator, no settings page. (Only the isolated
    /// test host still names 8079, to keep away from an older installed copy.)
    func testNoSourceStillServesTheAPI() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let gone = ["Sources/ClaudeVisualizerCore/ReadOnlyAPIListener.swift", "Sources/ClaudeVisualizerCore/ReadOnlyAPIHTTP.swift",
                    "Sources/ClaudeVisualizerCore/ReadOnlyCLI.swift", "Sources/VisualizerQueryHost/main.swift",
                    "visualizer/visualizer/ClaudeVisualizer/Services/ReadOnlyAPICoordinator.swift",
                    "visualizer/visualizer/ClaudeVisualizer/Views/ReadOnlyAPISettingsView.swift", "docs/READ-ONLY-API.md"]
        for path in gone {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), path)
        }
        var offenders: [String] = []
        for folder in ["Sources", "visualizer/visualizer/ClaudeVisualizer"] {
            let base = root.appendingPathComponent(folder)
            let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
            while let url = walker?.nextObject() as? URL {
                guard url.pathExtension == "swift", url.lastPathComponent != "HostSafety.swift",
                      let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                if text.contains("8079") || text.contains("ReadOnlyAPIListener") || text.contains("ReadOnlyAPICoordinator") {
                    offenders.append(url.lastPathComponent)
                }
            }
        }
        XCTAssertEqual(offenders, [])
    }
}
