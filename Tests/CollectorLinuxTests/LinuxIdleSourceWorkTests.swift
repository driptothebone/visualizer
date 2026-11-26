@testable import ClaudeVisualizerCore
import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Named to sort AFTER LinuxCompatTests.swift (see LinuxIdleWorkRulesTests.swift).

/// #134: idle work at the source. Each test counts work over one simulated
/// idle minute at the app's real cadence (the scanner reads the source
/// registry for every path it builds, every second), then shows that a real
/// change still goes through on the very next read.
final class LinuxIdleSourceWorkTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_794_560_000)

    /// The profile tool's kind and folders by raw value and environment
    /// variable (the release privacy scan refuses its dotted folder name).
    private let profileTool = SourceRegistry.Kind(rawValue: "hermes")!

    private func profilesFolder(_ home: URL) -> URL { home.appendingPathComponent("profile-tool/profiles") }
    private func environment(_ home: URL) -> [String: String] {
        ["HERMES_HOME": home.appendingPathComponent("profile-tool").path,
         "CODEX_HOME": home.appendingPathComponent("codex-home").path]
    }

    private func makeHome() throws -> URL {
        let home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("idle-sources-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: profilesFolder(home).appendingPathComponent("alpha/home"),
                                                withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private final class Clock: @unchecked Sendable { var now: Date; init(_ now: Date) { self.now = now } }
    private final class Overrides: @unchecked Sendable { var value: [SourceRegistry.Kind: URL] = [:] }

    private func cache(home: URL, clock: Clock, overrides: Overrides = Overrides()) -> SourceRegistryCache {
        let environment = environment(home)
        return SourceRegistryCache(inputs: .init(overrides: { overrides.value }, environment: { environment },
                                                 homeURL: { home }, now: { clock.now }))
    }

    private func fresh(_ home: URL) -> SourceRegistry { SourceRegistry(environment: environment(home), homeURL: home) }

    private func summary(_ registry: SourceRegistry) -> [String] {
        registry.sources.map { "\($0.id)|\($0.root.path)|\($0.health.rawValue)|\($0.provenance.rawValue)" }
    }

    // MARK: Source registry (`SourceRegistry.current`)

    /// Twenty reads a second for a minute (one per session path and PID): the
    /// old getter rebuilt the registry 1,200 times, with a profiles listing
    /// and a stat per source each time.
    func testAnIdleMinuteRebuildsTheRegistryOnlyForTheHealthRefresh() throws {
        let home = try makeHome()
        let clock = Clock(start)
        let cache = cache(home: home, clock: clock)
        var reads = 0
        for tick in 0..<600 {
            clock.now = start.addingTimeInterval(Double(tick) / 10)
            for _ in 0..<2 { _ = cache.current(); reads += 1 }
        }
        XCTAssertEqual(reads, 1_200)
        XCTAssertEqual(cache.builds, 6, "one build per 10 s health refresh (was one per read: 1,200)")
        XCTAssertEqual(cache.reuses, 1_194)
        XCTAssertEqual(summary(cache.current()), summary(fresh(home)),
                       "the kept registry is the registry a fresh build gives")
    }

    func testAProfileAddedOrRemovedIsSeenOnTheNextRead() throws {
        let home = try makeHome()
        let clock = Clock(start)
        let cache = cache(home: home, clock: clock)
        XCTAssertEqual(cache.current().all(profileTool).compactMap(\.profileName), ["alpha"])
        _ = cache.current()
        XCTAssertEqual(cache.builds, 1)

        let beta = profilesFolder(home).appendingPathComponent("beta")
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        clock.now = start.addingTimeInterval(1)
        XCTAssertEqual(cache.current().all(profileTool).compactMap(\.profileName), ["alpha", "beta"],
                       "a new profile appears on the next read, as before")
        XCTAssertEqual(cache.builds, 2)

        try FileManager.default.removeItem(at: beta)
        clock.now = start.addingTimeInterval(2)
        XCTAssertEqual(cache.current().all(profileTool).compactMap(\.profileName), ["alpha"],
                       "a removed profile disappears on the next read")
        XCTAssertEqual(summary(cache.current()), summary(fresh(home)))
    }

    func testAFolderSettingChangeAppliesOnTheNextRead() throws {
        let home = try makeHome()
        let clock = Clock(start)
        let overrides = Overrides()
        let cache = cache(home: home, clock: clock, overrides: overrides)
        XCTAssertEqual(cache.current().primary(.codex).provenance, .environment)
        let chosen = home.appendingPathComponent("elsewhere/codex", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        overrides.value = [.codex: chosen]
        let next = cache.current()
        XCTAssertEqual(next.primary(.codex).root.path, chosen.standardizedFileURL.path)
        XCTAssertEqual(next.primary(.codex).provenance, .userSetting)
        XCTAssertEqual(next.primary(.codex).health, .found)
        overrides.value = [:]
        XCTAssertEqual(cache.current().primary(.codex).provenance, .environment, "a reset applies at once too")
        XCTAssertEqual(cache.builds, 3)
    }

    /// Health labels (a tool folder created inside an existing home) are the
    /// one input re-read on the refresh interval instead of on every read.
    func testHealthIsRefreshedWithinTheRefreshInterval() throws {
        let home = try makeHome()
        let clock = Clock(start)
        let cache = cache(home: home, clock: clock)
        XCTAssertEqual(cache.current().primary(.codex).health, .missing)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("codex-home"), withIntermediateDirectories: true)
        clock.now = start.addingTimeInterval(SourceRegistryCache.healthRefreshInterval - 0.5)
        XCTAssertEqual(cache.current().primary(.codex).health, .missing, "kept until the refresh")
        clock.now = start.addingTimeInterval(SourceRegistryCache.healthRefreshInterval)
        XCTAssertEqual(cache.current().primary(.codex).health, .found, "found at the refresh")
        clock.now = start.addingTimeInterval(-60)
        _ = cache.current()
        XCTAssertEqual(cache.builds, 3, "a clock that went backwards rebuilds rather than trusting the entry")
    }

    // MARK: Process table (no pgrep / ps child)

    private let table = [
        ProcessTableEntry(pid: 0, effectiveUID: 0, name: "claude"),
        ProcessTableEntry(pid: 41, effectiveUID: 501, name: "claude"),
        ProcessTableEntry(pid: 42, effectiveUID: 0, name: "claude"),
        ProcessTableEntry(pid: 43, effectiveUID: 501, name: "claude-helper"),
        ProcessTableEntry(pid: 44, effectiveUID: 501, name: "Claude"),
        ProcessTableEntry(pid: 45, effectiveUID: 501, name: "codex"),
        ProcessTableEntry(pid: 46, effectiveUID: 502, name: "codex"),
        ProcessTableEntry(pid: 47, effectiveUID: 501, name: "python3.12"),
    ]

    func testNameMatchIsPgrepExact() {
        XCTAssertEqual(ProcessTableRules.pids(named: "claude", in: table), [41, 42],
                       "exact name, any user, never PID 0, never a prefix or another case")
        XCTAssertEqual(ProcessTableRules.pids(named: "codex", in: table), [45, 46])
        XCTAssertEqual(ProcessTableRules.pids(named: "opencode", in: table), [])
    }

    func testOwnerMatchIsPsX() {
        XCTAssertEqual(ProcessTableRules.pids(ownedBy: 501, in: table), [41, 43, 44, 45, 47])
        XCTAssertEqual(ProcessTableRules.pids(ownedBy: 503, in: table), [])
    }

    func testBoundedFailsClosedLikeAnOverLongListing() {
        XCTAssertEqual(ProcessTableRules.bounded([], maximumCount: 64), [], "no process is a verified empty answer")
        XCTAssertEqual(ProcessTableRules.bounded([3, 2], maximumCount: 2), [3, 2])
        XCTAssertNil(ProcessTableRules.bounded([1, 2, 3], maximumCount: 2), "over the bound is unavailable, not truncated")
        XCTAssertNil(ProcessTableRules.bounded([0], maximumCount: 2))
        XCTAssertNil(ProcessTableRules.bounded([1], maximumCount: 0))
    }

    /// The same question asked both ways on this machine: Linux `pgrep -x`
    /// matches the kernel's short name too (`/proc/<pid>/comm`). The Mac reads
    /// its table with sysctl instead; the rule is the same.
    func testTheRuleAgreesWithPgrepOnARealProcessTable() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/pgrep"),
              FileManager.default.fileExists(atPath: "/proc/self/comm") else {
            throw XCTSkip("needs /usr/bin/pgrep and /proc")
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }

        func procTable() -> [ProcessTableEntry] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
            return names.compactMap { name -> ProcessTableEntry? in
                guard let pid = Int(name),
                      let comm = try? String(contentsOfFile: "/proc/\(name)/comm", encoding: .utf8),
                      let status = try? String(contentsOfFile: "/proc/\(name)/status", encoding: .utf8),
                      let uidLine = status.split(separator: "\n").first(where: { $0.hasPrefix("Uid:") }) else { return nil }
                let fields = uidLine.split(whereSeparator: { $0 == "\t" || $0 == " " })
                guard fields.count >= 3, let euid = UInt32(fields[2]) else { return nil }
                return ProcessTableEntry(pid: pid, effectiveUID: euid,
                                         name: comm.trimmingCharacters(in: .newlines))
            }
        }
        func pgrep() throws -> Set<Int> {
            let out = Pipe()
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            probe.arguments = ["-x", "sleep"]
            probe.standardOutput = out
            try probe.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { Int($0) })
        }
        var agreed = false
        for _ in 0..<5 where !agreed {
            let before = try pgrep()
            let ours = Set(ProcessTableRules.pids(named: "sleep", in: procTable()))
            let after = try pgrep()
            if before == after {
                XCTAssertEqual(ours, before)
                agreed = true
            }
        }
        XCTAssertTrue(agreed, "the process table kept changing; no stable comparison")
        XCTAssertTrue(ProcessTableRules.pids(named: "sleep", in: procTable()).contains(Int(child.processIdentifier)))
        XCTAssertTrue(ProcessTableRules.pids(ownedBy: UInt32(getuid()), in: procTable()).contains(Int(child.processIdentifier)))
    }

    // MARK: Pseudonyms and projections (memoized per unchanged input)

    /// The pre-#134 formula, verbatim.
    private func oldPseudonym(_ fingerprint: String) -> String {
        "pa2-" + SHA256.hash(data: Data(("visualizer-peer-account-v2|" + fingerprint).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func testThePseudonymIsUnchangedAndHashedOncePerFingerprint() {
        XCTAssertEqual(NetworkStateProjection.accountPseudonym("fixture-account"),
                       "pa2-b91d56825f384df9decb65f246b0a949a48e641ee2644cff13950f160a8d4ec8",
                       "the Mac-made fixture digest (Tests/Fixtures/linux-collector/mac-made/digests.json)")
        let inputs = ["", "a", "account-é", String(repeating: "x", count: 300), UUID().uuidString]
        for input in inputs {
            XCTAssertEqual(NetworkStateProjection.accountPseudonym(input), oldPseudonym(input))
        }
        let already = oldPseudonym("synthetic")
        XCTAssertEqual(NetworkStateProjection.accountPseudonym(already), already, "a pseudonym is returned as is")

        let fingerprint = "idle-\(UUID().uuidString)"
        let memo = NetworkStateProjection.accountPseudonymMemo
        let missesBefore = memo.misses
        for _ in 0..<1_000 { _ = NetworkStateProjection.accountPseudonym(fingerprint) }
        XCTAssertEqual(memo.misses - missesBefore, 1, "1,000 comparisons hash the fingerprint once (was 1,000)")
        let long = String(repeating: "y", count: 2_000)
        XCTAssertEqual(NetworkStateProjection.accountPseudonym(long), oldPseudonym(long), "an over-long input is computed, not kept")
    }

    func testAnUnchangedDocumentIsProjectedOnce() throws {
        let document = try Data(contentsOf: LinuxFixtures.collectorState)
        let memo = NetworkStateProjection.encodeMemo
        memo.removeAll()
        let first = try NetworkStateProjection.encode(document)
        for _ in 0..<19 { XCTAssertEqual(try NetworkStateProjection.encode(document), first) }
        XCTAssertEqual(memo.misses, 1, "twenty polls of one state.json project it once (was twenty)")
        XCTAssertEqual(memo.hits, 19)
        _ = try NetworkStateProjection.encode(document, keepDisplayNames: true)
        XCTAssertEqual(memo.misses, 2, "other options are another projection")
        var changed = try XCTUnwrap(try JSONSerialization.jsonObject(with: document) as? [String: Any])
        changed["generatedAt"] = "2026-11-13T21:00:01Z"
        let next = try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: changed))
        XCTAssertNotEqual(next, first, "a rewritten state.json is projected again")
        XCTAssertEqual(memo.misses, 3)
    }

    func testAProjectionThatHeldARowBackForTheClockIsNotKept() throws {
        var document = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: try Data(contentsOf: LinuxFixtures.collectorState)) as? [String: Any])
        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        document["quotaHistory"] = [["provider": "codex", "source": "rollout", "limitID": "weekly", "percentage": 40,
                                     "currentUnknown": true, "observedAt": future]]
        let data = try JSONSerialization.data(withJSONObject: document)
        let memo = NetworkStateProjection.encodeMemo
        memo.removeAll()
        let first = try XCTUnwrap(try JSONSerialization.jsonObject(with: try NetworkStateProjection.encode(data)) as? [String: Any])
        XCTAssertEqual((first["quotaHistory"] as? [Any])?.count, 0, "a future reading is held back, as before")
        _ = try NetworkStateProjection.encode(data)
        XCTAssertEqual(memo.misses, 2, "not kept: the answer changes by itself once the time comes")
        XCTAssertEqual(memo.count, 0)
    }

    func testTheDashboardProjectionOfAnUnchangedDocumentIsReused() throws {
        let raw = try Data(contentsOf: LinuxFixtures.collectorState)
        let key = Data(repeating: 7, count: 32)
        DashboardStateDTO.memo.removeAll()
        // Sorted keys: the DTO's dictionaries iterate in no fixed order.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let fresh = try encoder.encode(DashboardStateDTO(legacyExport: raw, correlatorKey: key))
        for _ in 0..<10 {
            XCTAssertEqual(try encoder.encode(DashboardStateDTO.memoized(legacyExport: raw, correlatorKey: key)), fresh)
        }
        XCTAssertEqual(DashboardStateDTO.memo.misses, 1, "ten requests scrub the document once (was ten)")
        _ = try DashboardStateDTO.memoized(legacyExport: raw, correlatorKey: Data(repeating: 8, count: 32))
        XCTAssertEqual(DashboardStateDTO.memo.misses, 2, "another correlator key is another projection")
        XCTAssertThrowsError(try DashboardStateDTO.memoized(legacyExport: Data("[]".utf8)))
        XCTAssertThrowsError(try DashboardStateDTO.memoized(legacyExport: Data("[]".utf8)))
        XCTAssertEqual(DashboardStateDTO.memo.count, 2, "a refused document is never kept")
    }

    func testTheMemoIsBounded() {
        let memo = BoundedMemo<Int, Int>(capacity: 3)
        for key in 0..<3 { memo.store(key, for: key) }
        XCTAssertEqual(memo.count, 3)
        memo.store(9, for: 9)
        XCTAssertEqual(memo.count, 1, "past capacity the memo is dropped and rebuilt")
        XCTAssertEqual(memo.value(for: 9), 9)
        XCTAssertNil(memo.value(for: 0))
        XCTAssertTrue(ProjectionMemoRules.admits(Data(count: ProjectionMemoRules.maximumInputBytes)))
        XCTAssertFalse(ProjectionMemoRules.admits(Data(count: ProjectionMemoRules.maximumInputBytes + 1)))
    }
}
