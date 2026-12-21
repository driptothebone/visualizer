import ClaudeVisualizerCore
import Foundation
import Glibc
@testable import VisualizerCollectorKit
import XCTest

/// The daemon's parts on their own: the data folder, the settings file, the
/// Linux interface rule, the state writer and the arguments.
final class CollectorDaemonPartsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder {
            _ = chmod(folder.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: - Data folder

    func testDataFolderFollowsXDG() {
        let home = URL(fileURLWithPath: "/srv/accounts/fixture", isDirectory: true)
        XCTAssertEqual(LinuxDataDirectory.url(environment: ["XDG_DATA_HOME": "/srv/data"], home: home).path, "/srv/data/visualizer")
        XCTAssertEqual(LinuxDataDirectory.url(environment: [:], home: home).path, "/srv/accounts/fixture/.local/share/visualizer")
        XCTAssertEqual(LinuxDataDirectory.url(environment: ["XDG_DATA_HOME": ""], home: home).path,
                       "/srv/accounts/fixture/.local/share/visualizer", "an empty value is unset")
        XCTAssertEqual(LinuxDataDirectory.url(environment: ["XDG_DATA_HOME": "relative/data"], home: home).path,
                       "/srv/accounts/fixture/.local/share/visualizer", "a relative value is ignored, as XDG says")
        XCTAssertEqual(CollectorDataFolder.defaultURL(environment: ["XDG_DATA_HOME": "/srv/data"], home: home).path, "/srv/data/visualizer")
        // The command-line tool built for Linux dials the collector's socket.
        XCTAssertEqual(ControlChannel.defaultSocketURL(), LinuxDataDirectory.url().appendingPathComponent("control.sock"))
    }

    func testDataFolderIsPrivate() throws {
        let nested = folder.appendingPathComponent("share/visualizer", isDirectory: true)
        try CollectorDataFolder.prepare(nested)
        XCTAssertEqual(DaemonHarness.mode(nested), 0o700)
        XCTAssertEqual(DaemonHarness.mode(nested.deletingLastPathComponent()), 0o700, "missing parents are made private too")

        let loose = folder.appendingPathComponent("loose", isDirectory: true)
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try CollectorDataFolder.prepare(loose)
        XCTAssertEqual(DaemonHarness.mode(loose), 0o700, "an existing folder is made 0700")

        let open = folder.appendingPathComponent("open", isDirectory: true)
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(open.path, 0o777), 0)
        XCTAssertThrowsError(try CollectorDataFolder.prepare(open.appendingPathComponent("visualizer")),
                             "a folder others can write on the way is refused")
        XCTAssertThrowsError(try CollectorDaemon(.init(dataDirectory: open.appendingPathComponent("visualizer"))))
    }

    // MARK: - Settings file

    func testSettingsDefaultsAndFile() throws {
        let fresh = CollectorSettings()
        XCTAssertFalse(fresh.shareLAN || fresh.shareTailscale, "a fresh install shares nothing")
        XCTAssertTrue(fresh.requireKeyOnLAN && fresh.requireKeyOnTailscale, "a key is required from day one")
        XCTAssertFalse(fresh.requireKeyOnThisMachine || fresh.shareSessionNames)
        XCTAssertFalse(fresh.shareUsageNames, "profile and project names stay off until the owner turns them on")
        XCTAssertEqual(CollectorSettings.spec("peer.share-names")?.defaultValue, .bool(false))
        XCTAssertEqual(CollectorSettings.spec("peer.share-names")?.page, "network")
        XCTAssertNil(AppControlGate.accessOpeningSettings["peer.share-names"], "names open no network")
        XCTAssertEqual(CollectorSettings.spec("network.other-mac.tailscale-require-key")?.defaultValue, .bool(true))
        XCTAssertEqual(CollectorSettings.spec("network.other-mac.share-tailscale")?.defaultValue, .bool(false))
        XCTAssertNil(CollectorSettings.spec("network.dashboard"), "the collector holds no dashboard setting")
        XCTAssertEqual(CollectorSettings.ids.compactMap(CollectorSettings.spec).count, CollectorSettings.ids.count,
                       "every held id is in the catalogue")

        let url = folder.appendingPathComponent(CollectorDataFolder.settingsFileName)
        XCTAssertEqual(CollectorSettings.load(from: url).settings, fresh)
        XCTAssertNil(CollectorSettings.load(from: url).problem, "a missing file is a fresh install")

        var chosen = CollectorSettings()
        chosen.set("network.other-mac.share-tailscale", true)
        chosen.set("network.other-mac.lan-require-key", false)
        XCTAssertTrue(chosen.set("peer.share-names", true))
        XCTAssertEqual(chosen.peerNetwork, PeerNetworkSettings(lan: false, tailscale: true, requireKeyOnLAN: false,
                                                               requireKeyOnTailscale: true),
                       "names change no network or key requirement")
        try chosen.save(to: url)
        XCTAssertEqual(CollectorSettings.load(from: url).settings, chosen)
        XCTAssertEqual(DaemonHarness.mode(url), 0o600)

        for (text, why) in [("{", "not JSON"), (#"{"shareLAN": 1}"#, "a number is not a switch"),
                            (#"{"shareUsageNames": "yes"}"#, "a string is not a switch"),
                            (#"["shareLAN"]"#, "not an object")] {
            try Data(text.utf8).write(to: url)
            let loaded = CollectorSettings.load(from: url)
            XCTAssertEqual(loaded.settings, fresh, "\(why): the closed defaults")
            XCTAssertNotNil(loaded.problem, "\(why): and says so")
        }
        try Data(#"{"shareTailscale": true}"#.utf8).write(to: url)
        let partial = CollectorSettings.load(from: url).settings
        XCTAssertTrue(partial.shareTailscale && partial.requireKeyOnTailscale, "a missing field keeps its closed default")
    }

    // MARK: - Interfaces

    func testLinuxInterfaceRule() {
        let rows: [(String, String, Bool)] = [
            ("100.100.254.253", "tailscale0", true), ("fd7a:115c:a1e0::2", "tailscale0", true),
            ("100.100.254.253", "eth0", false), ("100.100.254.253", "wg0", false),
            ("192.168.1.20", "eth0", true), ("10.0.0.5", "enP7s7", true), ("10.0.0.5", "wlan0", true),
            ("192.168.1.20", "tailscale0", false), ("172.17.0.1", "docker0", false), ("172.18.0.1", "br-1a2b3c", false),
            ("10.8.0.2", "tun0", false), ("10.6.0.1", "wg0", false), ("192.168.122.1", "virbr0", false),
            ("10.0.0.5", "veth12ab", false), ("127.0.0.1", "lo", false), ("8.8.8.8", "eth0", false),
            ("2001:4860:4860::8888", "eth0", false), ("fe80::1", "eth0", false),
        ]
        for (address, name, expected) in rows {
            XCTAssertEqual(LinuxNetworkInterfaces.permits(address: address, interface: name), expected, "\(address) on \(name)")
        }
        for address in LinuxNetworkInterfaces.activeAddresses() {
            let scope = DashboardNetworkScope.classify(address)
            XCTAssertTrue(scope == .lan || scope == .tailscale, "\(address) is a LAN or Tailscale address, never loopback or public")
        }
    }

    // MARK: - State writer

    func testStateIsWrittenAtomicallyFromTheCollectors() throws {
        let stateURL = folder.appendingPathComponent(CollectorDataFolder.stateFileName)
        let writer = CollectorStateWriter(
            stateURL: stateURL, machineName: "linux-fixture",
            collectors: [FakeCollector(provider: "codex", sessions: [DaemonHarness.session]), FakeCollector(provider: "claude", fails: true)],
            processes: FixedProcessTable([]))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let state = try XCTUnwrap(writer.writeOnce(now: now))
        XCTAssertEqual(try Data(contentsOf: stateURL), try state.encoded())
        XCTAssertEqual(DaemonHarness.mode(stateURL), 0o600)
        let object = try LinuxFixtures.jsonObject(try Data(contentsOf: stateURL))
        XCTAssertEqual(object["unreadProviders"] as? [String], ["claude"], "a failed reader is named")
        XCTAssertNil(object["counts"], "and the machine total is withheld")
        XCTAssertEqual(writer.status.writtenAt, now)

        writer.writeOnce(now: now.addingTimeInterval(15))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".visualizer-write-") }
        XCTAssertEqual(leftovers, [], "no temporary file is left behind")
        XCTAssertEqual(writer.status.writtenAt, now.addingTimeInterval(15))
    }

    func testNoCollectorsWritesNothingAndRemovesALeftover() throws {
        let stateURL = folder.appendingPathComponent(CollectorDataFolder.stateFileName)
        try SecureAtomicFileWriter.write(Data(#"{"sessions":[]}"#.utf8), to: stateURL)
        let writer = CollectorStateWriter(stateURL: stateURL, machineName: nil, collectors: [], processes: FixedProcessTable([]))
        XCTAssertNil(writer.writeOnce())
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path), "an old document is never served as current")
        XCTAssertNil(writer.status.state)
        XCTAssertNotNil(writer.status.problem)
    }

    func testListenerAnswers503WithoutAState() throws {
        let harness = try DaemonHarness(collectors: [], folder: folder.appendingPathComponent("h", isDirectory: true))
        defer { harness.close() }
        XCTAssertEqual(harness.get()?.status, 503, "no readers: the Mac hears the state is missing, not an empty machine")
    }

    // MARK: - Arguments

    func testArguments() {
        guard case .success(let defaults) = CollectorArguments.parse([]) else { return XCTFail("no arguments parse") }
        XCTAssertEqual(defaults.action, .run)
        XCTAssertNil(defaults.dataDirectory)
        XCTAssertEqual(defaults.peerPort, 8078)
        guard case .success(let given) = CollectorArguments.parse(["--data-dir", "/srv/collector-data", "--peer-port", "0", "--interval", "30"]) else {
            return XCTFail("flags parse")
        }
        XCTAssertEqual(given.dataDirectory, "/srv/collector-data")
        XCTAssertEqual(given.peerPort, 0)
        XCTAssertEqual(given.interval, 30)
        if case .success(let version) = CollectorArguments.parse(["--version"]) { XCTAssertEqual(version.action, .version) } else { XCTFail() }
        for bad in [["--data-dir", "relative"], ["--peer-port", "70000"], ["--interval", "0"], ["--data-dir"], ["--bogus"]] {
            if case .success = CollectorArguments.parse(bad) { XCTFail("\(bad) is refused") }
        }
    }
}
