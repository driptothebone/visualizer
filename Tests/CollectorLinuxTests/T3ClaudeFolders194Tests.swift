@testable import ClaudeVisualizerCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Glibc
import SQLite3
import VisualizerCollectorKit
import XCTest

/// #194: T3 Code runs Claude Code with its own Claude folder
/// (`CLAUDE_CONFIG_DIR` under `~/.t3/userdata/providers`). Those folders are
/// read together with the primary one, however the app was launched; each
/// call counts once; nothing is written there. Synthetic folders only: every
/// test builds its own home under the temporary directory.
final class T3ClaudeFolders194Tests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    private var conventional: URL { home.appendingPathComponent(".claude", isDirectory: true) }
    private var providers: URL { home.appendingPathComponent(".t3/userdata/providers", isDirectory: true) }
    private var t3Claude: URL { providers.appendingPathComponent("claude-instance", isDirectory: true) }
    private let installation = "inst-t3-194"
    private let day = "2026-12-01"

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// A Claude folder as Claude Code leaves it: `projects` and `sessions`.
    private func makeClaudeFolder(_ url: URL) throws {
        try makeFolder(url.appendingPathComponent("projects", isDirectory: true))
        try makeFolder(url.appendingPathComponent("sessions", isDirectory: true))
    }

    private func registry(environment: [String: String] = [:],
                          overrides: [SourceRegistry.Kind: URL] = [:]) -> SourceRegistry {
        SourceRegistry(environment: environment, homeURL: home, overrides: overrides)
    }

    private func claudeRoots(_ registry: SourceRegistry) -> [String] {
        registry.all(.claude).map { $0.root.standardizedFileURL.path }
    }

    private func claudeLine(id: String, output: Int, session: String, at time: String = "10:00:00") -> String {
        let object: [String: Any] = [
            "type": "assistant", "timestamp": "\(day)T\(time).000Z", "cwd": "/srv/fixture/t3-194",
            "requestId": "req-\(id)", "sessionId": session,
            "message": ["id": "msg-\(id)", "model": "claude-sonnet-4-5",
                        "usage": ["input_tokens": 10, "output_tokens": output]],
        ]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    @discardableResult
    private func writeTranscript(in claudeFolder: URL, session: String, lines: [String]) throws -> URL {
        let folder = claudeFolder.appendingPathComponent("projects/-srv-fixture-t3-194", isDirectory: true)
        try makeFolder(folder)
        let file = folder.appendingPathComponent("\(session).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        return file
    }

    private func append(_ lines: [String], to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    private var ledgerPath: String { root.appendingPathComponent("usage-ledger.db").path }

    private func openStore() throws -> UsageLedgerStore {
        let store = try UsageLedgerStore(path: ledgerPath)
        _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-194", createdAtMs: 1)
        return store
    }

    private func importer(_ registry: SourceRegistry) -> CLILedgerImporter {
        CLILedgerImporter(configuration: .init(registry: registry, installationID: installation))
    }

    /// Output tokens the ledger holds for Claude Code.
    private func outputTokens() throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(ledgerPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let text = "SELECT COALESCE(SUM(output_tokens), 0) FROM usage_fact WHERE harness = 'claudeCode';"
        guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private let nowMs: Int64 = 1_800_000_000_000

    // MARK: Which folders are read

    func testNormalLaunchReadsTheConventionalFolderAndT3CodesOwn() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let sources = registry()
        XCTAssertEqual(sources.primary(.claude).root.standardizedFileURL.path, conventional.path)
        XCTAssertEqual(sources.primary(.claude).provenance, .conventional)
        XCTAssertEqual(claudeRoots(sources), [conventional.path, t3Claude.path])
        let t3 = try XCTUnwrap(sources.t3ClaudeSources.first)
        XCTAssertEqual(t3.provenance, .t3Provider)
        XCTAssertNil(t3.profileName, "not a profile: no profile attribution")
        XCTAssertEqual(sources.claudeSessionHomes.map { $0.root.standardizedFileURL.path },
                       [conventional.path, t3Claude.path])
    }

    func testAnInheritedT3CodeFolderDoesNotReplaceTheConventionalOne() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let sources = registry(environment: ["CLAUDE_CONFIG_DIR": t3Claude.path])
        XCTAssertEqual(sources.primary(.claude).root.standardizedFileURL.path, conventional.path,
                       "a shell T3 Code started must not move the primary folder")
        XCTAssertEqual(sources.primary(.claude).provenance, .conventional)
        XCTAssertEqual(claudeRoots(sources), [conventional.path, t3Claude.path],
                       "named by the environment and found by discovery: listed once")
    }

    func testAnInheritedT3CodeFolderWithoutProjectsYetIsStillRead() throws {
        try makeClaudeFolder(conventional)
        try makeFolder(t3Claude)
        let sources = registry(environment: ["CLAUDE_CONFIG_DIR": t3Claude.path])
        XCTAssertEqual(sources.primary(.claude).root.standardizedFileURL.path, conventional.path)
        XCTAssertEqual(claudeRoots(sources), [conventional.path, t3Claude.path])
    }

    func testTheUsersOwnClaudeConfigDirKeepsItsMeaning() throws {
        let own = home.appendingPathComponent("my-claude", isDirectory: true)
        try makeClaudeFolder(own)
        try makeClaudeFolder(t3Claude)
        let sources = registry(environment: ["CLAUDE_CONFIG_DIR": own.path])
        XCTAssertEqual(sources.primary(.claude).root.standardizedFileURL.path, own.path)
        XCTAssertEqual(sources.primary(.claude).provenance, .environment)
        XCTAssertEqual(claudeRoots(sources), [own.path, t3Claude.path])
    }

    func testAnExplicitFolderSettingStaysPrimaryAndT3CodesFoldersAreAdded() throws {
        let chosen = home.appendingPathComponent("chosen-claude", isDirectory: true)
        try makeClaudeFolder(chosen)
        try makeClaudeFolder(t3Claude)
        let sources = registry(environment: ["CLAUDE_CONFIG_DIR": t3Claude.path], overrides: [.claude: chosen])
        XCTAssertEqual(sources.primary(.claude).root.standardizedFileURL.path, chosen.path)
        XCTAssertEqual(sources.primary(.claude).provenance, .userSetting)
        XCTAssertEqual(claudeRoots(sources), [chosen.path, t3Claude.path])
    }

    func testASettingThatNamesT3CodesFolderReadsItOnce() throws {
        try makeClaudeFolder(t3Claude)
        let sources = registry(overrides: [.claude: t3Claude])
        XCTAssertEqual(claudeRoots(sources), [t3Claude.path], "the same folder twice is read once")
        XCTAssertTrue(sources.t3ClaudeSources.isEmpty)
    }

    func testTheSameFolderReachedThroughALinkIsReadOnce() throws {
        try makeClaudeFolder(t3Claude)
        // `~/.claude` is a link to T3 Code's folder.
        try FileManager.default.createSymbolicLink(at: conventional, withDestinationURL: t3Claude)
        let sources = registry()
        XCTAssertEqual(claudeRoots(sources), [conventional.path])
        XCTAssertTrue(sources.t3ClaudeSources.isEmpty)
    }

    func testDiscoveryIsByContentBoundedAndFollowsNoLink() throws {
        try makeClaudeFolder(conventional)
        // Found: a real folder with `projects`, directly or one level down.
        try makeClaudeFolder(providers.appendingPathComponent("first"))
        try makeClaudeFolder(providers.appendingPathComponent("grouped/second"))
        // Not found: no `projects`, a hidden name, `projects` that is a link,
        // an instance that is a link, and a folder two levels down.
        try makeFolder(providers.appendingPathComponent("antigravity/abc/conversations"))
        try makeClaudeFolder(providers.appendingPathComponent(".hidden"))
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try makeClaudeFolder(outside)
        try makeFolder(providers.appendingPathComponent("linked-projects"))
        try FileManager.default.createSymbolicLink(
            at: providers.appendingPathComponent("linked-projects/projects"),
            withDestinationURL: outside.appendingPathComponent("projects"))
        try FileManager.default.createSymbolicLink(at: providers.appendingPathComponent("linked-instance"),
                                                   withDestinationURL: outside)
        try makeClaudeFolder(providers.appendingPathComponent("deep/one/two"))
        let found = T3ProviderFolders.claudeHomes(home: home).map(\.path)
        XCTAssertEqual(found, [providers.appendingPathComponent("first").path,
                               providers.appendingPathComponent("grouped/second").path])
    }

    func testAProvidersFolderThatIsALinkIsNotFollowed() throws {
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try makeClaudeFolder(elsewhere.appendingPathComponent("instance"))
        try makeFolder(providers.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: providers, withDestinationURL: elsewhere)
        XCTAssertEqual(T3ProviderFolders.claudeHomes(home: home), [])
    }

    func testWithoutT3CodeNothingChanges() throws {
        try makeClaudeFolder(conventional)
        let plain = SourceRegistry(environment: [:], homeURL: home, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
        let current = registry()
        XCTAssertEqual(current.sources.map(\.id), plain.sources.map(\.id))
        XCTAssertEqual(current.sources.map(\.root), plain.sources.map(\.root))
        XCTAssertEqual(current.sources.map(\.provenance), plain.sources.map(\.provenance))
        XCTAssertTrue(current.t3ClaudeSources.isEmpty)
        // And an environment that names no T3 Code folder is unchanged.
        let own = home.appendingPathComponent("my-claude", isDirectory: true)
        let named = registry(environment: ["CLAUDE_CONFIG_DIR": own.path])
        XCTAssertEqual(named.primary(.claude).root.standardizedFileURL.path, own.path)
        XCTAssertEqual(named.all(.claude).count, 1)
    }

    func testAFolderThatAppearsLaterIsReadAfterTheRefresh() throws {
        try makeClaudeFolder(conventional)
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let home = self.home
        let cache = SourceRegistryCache(inputs: .init(overrides: { [:] }, environment: { [:] }, homeURL: { home },
                                                      now: { clock.now }))
        XCTAssertTrue(cache.current().t3ClaudeSources.isEmpty)
        try makeClaudeFolder(t3Claude)
        clock.now = clock.now.addingTimeInterval(SourceRegistryCache.healthRefreshInterval)
        XCTAssertEqual(cache.current().t3ClaudeSources.map { $0.root.standardizedFileURL.path }, [t3Claude.path],
                       "picked up without a restart")
    }

    // MARK: Usage: each call once

    func testUsageInBothFoldersIsRecordedTogether() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        try writeTranscript(in: conventional, session: "c1940000-0000-4000-8000-000000000001",
                            lines: [claudeLine(id: "a", output: 5, session: "c1940000-0000-4000-8000-000000000001")])
        try writeTranscript(in: t3Claude, session: "c1940000-0000-4000-8000-000000000002",
                            lines: [claudeLine(id: "b", output: 7, session: "c1940000-0000-4000-8000-000000000002")])
        let store = try openStore()
        defer { store.close() }
        let round = importer(registry()).runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(round.filesCommitted, 2)
        XCTAssertEqual(try outputTokens(), 12, "both folders' usage")
    }

    func testATranscriptInBothFoldersCountsOnce() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let session = "c1940000-0000-4000-8000-000000000003"
        let lines = [claudeLine(id: "a", output: 5, session: session), claudeLine(id: "b", output: 6, session: session, at: "10:01:00")]
        try writeTranscript(in: conventional, session: session, lines: lines)
        try writeTranscript(in: t3Claude, session: session, lines: lines)
        let store = try openStore()
        defer { store.close() }
        let round = importer(registry()).runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(round.filesSeen, 1)
        XCTAssertEqual(try outputTokens(), 11)
        _ = importer(registry()).runRound(store: store, nowMs: nowMs + 1000)
        XCTAssertEqual(try outputTokens(), 11, "a second round adds nothing")
    }

    func testUpgradeFromReadingOnlyThePrimaryFolder() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let mainSession = "c1940000-0000-4000-8000-000000000004"
        let t3Session = "c1940000-0000-4000-8000-000000000005"
        try writeTranscript(in: conventional, session: mainSession, lines: [claudeLine(id: "a", output: 5, session: mainSession)])
        try writeTranscript(in: t3Claude, session: t3Session, lines: [claudeLine(id: "b", output: 7, session: t3Session)])
        let store = try openStore()
        defer { store.close() }
        // The release before: the primary folder only.
        let before = CLILedgerImporter(configuration: .init(
            claudeProjectsRoot: conventional.appendingPathComponent("projects"), codexSessionsRoot: nil,
            installationID: installation))
        _ = before.runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(try outputTokens(), 5)
        // This release, in a new process: the primary folder's positions hold.
        let round = importer(registry()).runRound(store: store, nowMs: nowMs + 1000)
        XCTAssertEqual(round.filesCommitted, 1, "only T3 Code's file is new")
        XCTAssertEqual(try outputTokens(), 12)
    }

    func testUpgradeAfterAnInheritedLaunchHadReadT3CodesFolder() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let mainSession = "c1940000-0000-4000-8000-000000000006"
        let t3Session = "c1940000-0000-4000-8000-000000000007"
        try writeTranscript(in: conventional, session: mainSession, lines: [claudeLine(id: "a", output: 5, session: mainSession)])
        let t3File = try writeTranscript(in: t3Claude, session: t3Session,
                                         lines: [claudeLine(id: "b", output: 7, session: t3Session)])
        let store = try openStore()
        defer { store.close() }
        // The release before, launched from a T3 Code shell: T3 Code's folder
        // was the only one, with read positions for its files.
        let inherited = CLILedgerImporter(configuration: .init(
            claudeProjectsRoot: t3Claude.appendingPathComponent("projects"), codexSessionsRoot: nil,
            installationID: installation))
        _ = inherited.runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(try outputTokens(), 7)
        // This release, launched normally: T3 Code's file keeps its position.
        let round = importer(registry()).runRound(store: store, nowMs: nowMs + 1000)
        XCTAssertEqual(round.filesCommitted, 1, "only the primary folder's file is new")
        XCTAssertEqual(try outputTokens(), 12)
        // Growth in T3 Code's file is read from where it stopped.
        try append([claudeLine(id: "c", output: 3, session: t3Session, at: "10:02:00")], to: t3File)
        _ = importer(registry()).runRound(store: store, nowMs: nowMs + 2000)
        XCTAssertEqual(try outputTokens(), 15)
    }

    func testAFolderThatAppearsLaterIsReadOnTheNextRound() throws {
        try makeClaudeFolder(conventional)
        let mainSession = "c1940000-0000-4000-8000-000000000008"
        try writeTranscript(in: conventional, session: mainSession, lines: [claudeLine(id: "a", output: 5, session: mainSession)])
        let store = try openStore()
        defer { store.close() }
        let ledger = importer(registry())
        _ = ledger.runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(try outputTokens(), 5)
        try makeClaudeFolder(t3Claude)
        let t3Session = "c1940000-0000-4000-8000-000000000009"
        try writeTranscript(in: t3Claude, session: t3Session, lines: [claudeLine(id: "b", output: 7, session: t3Session)])
        // Each round takes its configuration from the current registry, as
        // the Mac's ledger service and the collector's round do.
        ledger.configuration = .init(registry: registry(), installationID: installation)
        _ = ledger.runRound(store: store, nowMs: nowMs + 1000)
        XCTAssertEqual(try outputTokens(), 12)
    }

    func testTheCollectorLedgerReadsT3CodesFolder() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let t3Session = "c1940000-0000-4000-8000-00000000000a"
        try writeTranscript(in: t3Claude, session: t3Session, lines: [claudeLine(id: "b", output: 7, session: t3Session)])
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "linux-collector-194")
        let ledger = CollectorUsageLedger(.init(dataDirectory: data, environment: ["HOME": home.path], homeURL: home,
                                                machineID: machineID,
                                                proposedInstallationID: HermesLedgerInstallationIdentity.installationID(machineID: machineID),
                                                machineName: "linux-fixture"))
        let outcome = ledger.ingest(now: Date(timeIntervalSince1970: Double(nowMs) / 1000))
        XCTAssertNil(outcome.ledgerFailure)
        let store = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { store.close() }
        let facts = try PeerUsageExchange.document(store: store, machineName: nil, shareNames: false).facts
        XCTAssertEqual(facts.filter { $0.harness.rawValue == "claudeCode" }.compactMap { $0.counts.outputTokens }.reduce(0, +), 7)
    }

    // MARK: Live sessions on Linux

    private func writeSession(in claudeFolder: URL, pid: Int32, session: String, cwd: String) throws {
        let object: [String: Any] = ["pid": Int(pid), "sessionId": session, "cwd": cwd,
                                     "startedAt": 1_800_000_000_000.0, "entrypoint": "cli", "status": "idle"]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: claudeFolder.appendingPathComponent("sessions/\(pid).json"))
    }

    private func writeLiveTranscript(in claudeFolder: URL, cwd: String, session: String, output: Int) throws {
        let line: [String: Any] = [
            "type": "assistant", "timestamp": "2027-01-15T08:00:05.000Z", "cwd": cwd, "sessionId": session,
            "message": ["id": "msg-\(session.suffix(4))", "model": "claude-sonnet-4-5", "role": "assistant",
                        "usage": ["input_tokens": 10, "output_tokens": output],
                        "content": [["type": "text", "text": "ok"]]],
        ]
        let data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
        let folder = claudeFolder.appendingPathComponent("projects/\(PathFormatting.claudeProjectDirName(from: cwd))",
                                                          isDirectory: true)
        try makeFolder(folder)
        try (String(decoding: data, as: UTF8.self) + "\n").write(to: folder.appendingPathComponent("\(session).jsonl"),
                                                               atomically: true, encoding: .utf8)
    }

    private func liveHome() throws -> (FixedProcessTable, main: String, t3: String) {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let mainWork = root.appendingPathComponent("work/main-project", isDirectory: true)
        let t3Work = root.appendingPathComponent("work/t3-project", isDirectory: true)
        try makeFolder(mainWork)
        try makeFolder(t3Work)
        let main = "c1940000-0000-4000-8000-0000000000b1"
        let t3 = "c1940000-0000-4000-8000-0000000000b2"
        try writeSession(in: conventional, pid: 7101, session: main, cwd: mainWork.path)
        try writeSession(in: t3Claude, pid: 7102, session: t3, cwd: t3Work.path)
        try writeLiveTranscript(in: conventional, cwd: mainWork.path, session: main, output: 3)
        try writeLiveTranscript(in: t3Claude, cwd: t3Work.path, session: t3, output: 4)
        let started = Date(timeIntervalSince1970: 1_800_000_000 - 1)
        return (FixedProcessTable([CollectorProcess(pid: 7101, parentPID: 1, startedAt: started),
                                   CollectorProcess(pid: 7102, parentPID: 1, startedAt: started)]), main, t3)
    }

    private var liveNow: Date { Date(timeIntervalSince1970: 1_800_000_100) }

    func testLiveSessionsFromBothFoldersAreRows() throws {
        let (processes, main, t3) = try liveHome()
        let sources = SourceRegistry(environment: [:], homeURL: home, health: { _ in .found },
                                     profileNames: { _ in [] }, fileExists: { _ in false }, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
        let collector = ClaudeCodeCollector(sources: sources, timeZone: TimeZone(identifier: "UTC")!)
        let reading = try collector.collect(processes: processes, now: liveNow)
        XCTAssertEqual(Set(reading.sessions.map(\.id)), [main, t3])
        let t3Row = try XCTUnwrap(reading.sessions.first { $0.id == t3 })
        XCTAssertEqual(t3Row.model, "claude-sonnet-4-5", "the transcript is read in T3 Code's folder")
    }

    func testLiveSessionsWithAnInheritedT3CodeFolder() throws {
        let (processes, main, t3) = try liveHome()
        let sources = SourceRegistry(environment: ["CLAUDE_CONFIG_DIR": t3Claude.path], homeURL: home,
                                     health: { _ in .found }, profileNames: { _ in [] }, fileExists: { _ in false },
                                     t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
        let collector = ClaudeCodeCollector(sources: sources, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(collector.claudeRoot.path, conventional.path)
        let reading = try collector.collect(processes: processes, now: liveNow)
        XCTAssertEqual(Set(reading.sessions.map(\.id)), [main, t3], "one row each, the T3 folder read once")
    }

    func testANewT3CodeFolderIsSeenByTheCollectorWithoutARestart() throws {
        let (processes, main, t3) = try liveHome()
        let parked = root.appendingPathComponent("parked", isDirectory: true)
        try FileManager.default.moveItem(at: t3Claude, to: parked)
        let collector = ClaudeCodeCollector(
            sources: SourceRegistry(environment: [:], homeURL: home, health: { _ in .found }, profileNames: { _ in [] },
                                    fileExists: { _ in false }, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] }),
            timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(Set(try collector.collect(processes: processes, now: liveNow).sessions.map(\.id)), [main])
        try FileManager.default.moveItem(at: parked, to: t3Claude)
        XCTAssertEqual(Set(try collector.collect(processes: processes, now: liveNow.addingTimeInterval(1)).sessions.map(\.id)),
                       [main], "between refreshes the folders are not listed again")
        let later = liveNow.addingTimeInterval(ClaudeCodeCollector.additionalRootsRefreshInterval)
        XCTAssertEqual(Set(try collector.collect(processes: processes, now: later).sessions.map(\.id)), [main, t3])
    }

    func testWithoutT3CodeTheCollectorIsUnchanged() throws {
        let (processes, main, _) = try liveHome()
        try FileManager.default.removeItem(at: home.appendingPathComponent(".t3"))
        let collector = ClaudeCodeCollector(sources: registry(), timeZone: TimeZone(identifier: "UTC")!)
        let plain = ClaudeCodeCollector(claudeRoot: conventional, timeZone: TimeZone(identifier: "UTC")!)
        let reading = try collector.collect(processes: processes, now: liveNow)
        XCTAssertEqual(reading.sessions.map(\.id), [main])
        XCTAssertEqual(reading, try plain.collect(processes: processes, now: liveNow))
    }

    // MARK: Nothing is written to T3 Code's folder

    func testNothingIsWrittenToT3CodesFolder() throws {
        let (processes, _, _) = try liveHome()
        let t3Session = "c1940000-0000-4000-8000-00000000000c"
        try writeTranscript(in: t3Claude, session: t3Session, lines: [claudeLine(id: "z", output: 2, session: t3Session)])
        let before = try FileTreeSnapshot(home.appendingPathComponent(".t3"))
        let collector = ClaudeCodeCollector(sources: registry(), timeZone: TimeZone(identifier: "UTC")!)
        _ = try collector.collect(processes: processes, now: liveNow)
        let store = try openStore()
        _ = importer(registry()).runRound(store: store, nowMs: nowMs)
        store.close()
        XCTAssertEqual(try FileTreeSnapshot(home.appendingPathComponent(".t3")), before)
    }

    func testTheStatusLineIsNeverAddedInsideT3CodesFolder() {
        XCTAssertTrue(HookProvisioningRules.mayWriteSettings(claudeFolder: conventional, home: home))
        XCTAssertFalse(HookProvisioningRules.mayWriteSettings(claudeFolder: t3Claude, home: home))
        XCTAssertFalse(HookProvisioningRules.mayWriteSettings(
            claudeFolder: home.appendingPathComponent(".t3/elsewhere"), home: home))
        XCTAssertTrue(HookProvisioningRules.mayWriteSettings(
            claudeFolder: home.appendingPathComponent(".t3-like"), home: home), "a prefix is not the folder")
    }

    func testTheStatusLineIsNeverAddedThroughALinkIntoT3CodesFolder() throws {
        try makeClaudeFolder(t3Claude)
        try FileManager.default.createSymbolicLink(at: conventional, withDestinationURL: t3Claude)
        XCTAssertFalse(HookProvisioningRules.mayWriteSettings(claudeFolder: conventional, home: home))
    }

    // MARK: What a person sees

    func testDoctorCountsT3CodesFoldersWithoutAPath() throws {
        try makeClaudeFolder(conventional)
        let plain = AppControlDoctor.sourcesChecks(registry())
        XCTAssertEqual(plain.map(\.id), ["sources.claude", "sources.codex"])
        XCTAssertEqual(plain.map(\.summary), ["Claude Code: reading its standard folder.", "Codex: reading its standard folder."])
        try makeClaudeFolder(t3Claude)
        try makeCodexFolder(codexWork)
        try writeSettings(["codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work"]]])
        let checks = AppControlDoctor.sourcesChecks(registry())
        XCTAssertEqual(checks.map(\.area), ["sources", "sources"])
        XCTAssertEqual(checks.map(\.status), ["ok", "ok"])
        XCTAssertTrue(checks[0].summary.contains("1 T3 Code folder"), checks[0].summary)
        XCTAssertTrue(checks[1].summary.hasPrefix("Codex: reading its standard folder and 1 T3 Code folder"), checks[1].summary)
        for check in checks {
            XCTAssertFalse(check.summary.contains(root.path), "no path")
            XCTAssertFalse(check.summary.contains("claude-instance") || check.summary.contains("codex-work"), "no folder name")
        }
        XCTAssertTrue(DoctorCheck.areas.contains("sources"))
        XCTAssertTrue(VisualizerDoctor.appAreas.contains("sources"))
    }

    // MARK: Codex: an inherited CODEX_HOME (review of #197)

    private var conventionalCodex: URL { home.appendingPathComponent(".codex", isDirectory: true) }
    private var codexShadow: URL { providers.appendingPathComponent("codex/work/shadow", isDirectory: true) }
    private var codexWork: URL { home.appendingPathComponent("codex-work", isDirectory: true) }

    private func makeCodexFolder(_ url: URL) throws {
        try makeFolder(url.appendingPathComponent("sessions", isDirectory: true))
    }

    private func codexRoots(_ registry: SourceRegistry) -> [String] {
        registry.all(.codex).map { $0.root.standardizedFileURL.path }
    }

    private func codexLines(thread: String, output: Int) -> [String] {
        func line(_ type: String, _ payload: [String: Any], _ time: String) -> String {
            let object: [String: Any] = ["timestamp": "\(day)T\(time).000Z", "type": type, "payload": payload]
            return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        return [
            line("session_meta", ["id": thread, "cwd": "/srv/fixture/t3-194", "model": "gpt-5"], "10:00:00"),
            line("turn_context", ["cwd": "/srv/fixture/t3-194", "model": "gpt-5"], "10:00:01"),
            line("event_msg", ["type": "token_count", "info": ["total_token_usage": [
                "input_tokens": 100, "output_tokens": output, "total_tokens": 100 + output]]], "10:00:02"),
        ]
    }

    private func writeRollout(in codexFolder: URL, thread: String, output: Int) throws {
        let folder = codexFolder.appendingPathComponent("sessions/2026/12/01", isDirectory: true)
        try makeFolder(folder)
        try Data((codexLines(thread: thread, output: output).joined(separator: "\n") + "\n").utf8)
            .write(to: folder.appendingPathComponent("rollout-2026-12-01T10-00-00-\(thread).jsonl"))
    }

    /// Output tokens the ledger holds for Codex.
    private func codexOutputTokens() throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(ledgerPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let text = "SELECT COALESCE(SUM(output_tokens), 0) FROM usage_fact WHERE harness = 'codexCLI';"
        guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func testAnInheritedT3CodexHomeWhoseSessionsLinkBackIsNotPrimaryAndReadOnce() throws {
        try makeCodexFolder(conventionalCodex)
        try writeRollout(in: conventionalCodex, thread: "0194c0de-0000-4000-8000-000000000001", output: 5)
        // T3 Code's shadow home: its own sign-in, the shared folders linked.
        try makeFolder(codexShadow)
        try FileManager.default.createSymbolicLink(at: codexShadow.appendingPathComponent("sessions"),
                                                   withDestinationURL: conventionalCodex.appendingPathComponent("sessions"))
        try Data("{}".utf8).write(to: codexShadow.appendingPathComponent("auth.json"))
        let sources = registry(environment: ["CODEX_HOME": codexShadow.path])
        XCTAssertEqual(sources.primary(.codex).root.standardizedFileURL.path, conventionalCodex.path,
                       "a shell T3 Code started must not move the Codex primary folder (or its account)")
        XCTAssertEqual(sources.primary(.codex).provenance, .conventional)
        XCTAssertEqual(codexRoots(sources), [conventionalCodex.path], "its sessions are the primary ones: one listing")
        let store = try openStore()
        defer { store.close() }
        _ = importer(sources).runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(try codexOutputTokens(), 5)
        XCTAssertEqual(CodexCollector(sources: sources).codexRoot.path, conventionalCodex.path)
    }

    func testAnInheritedT3CodexHomeWithItsOwnSessionsIsAddedAndEachCallCountsOnce() throws {
        try makeCodexFolder(conventionalCodex)
        try makeCodexFolder(codexShadow)
        try writeRollout(in: conventionalCodex, thread: "0194c0de-0000-4000-8000-000000000002", output: 5)
        // The same rollout in both, and one only in T3 Code's folder.
        try writeRollout(in: codexShadow, thread: "0194c0de-0000-4000-8000-000000000002", output: 5)
        try writeRollout(in: codexShadow, thread: "0194c0de-0000-4000-8000-000000000003", output: 7)
        let sources = registry(environment: ["CODEX_HOME": codexShadow.path])
        XCTAssertEqual(sources.primary(.codex).root.standardizedFileURL.path, conventionalCodex.path)
        XCTAssertEqual(codexRoots(sources), [conventionalCodex.path, codexShadow.path])
        let t3 = try XCTUnwrap(sources.t3Sources(.codex).first)
        XCTAssertEqual(t3.provenance, .t3Provider)
        XCTAssertNil(t3.claudeIdentityURL)
        let store = try openStore()
        defer { store.close() }
        _ = importer(sources).runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(try codexOutputTokens(), 12, "the copied rollout counts once")
        _ = importer(sources).runRound(store: store, nowMs: nowMs + 1000)
        XCTAssertEqual(try codexOutputTokens(), 12)
    }

    func testTheUsersOwnCodexHomeKeepsItsMeaning() throws {
        let own = home.appendingPathComponent("my-codex", isDirectory: true)
        try makeCodexFolder(own)
        let sources = registry(environment: ["CODEX_HOME": own.path])
        XCTAssertEqual(sources.primary(.codex).root.standardizedFileURL.path, own.path)
        XCTAssertEqual(sources.primary(.codex).provenance, .environment)
        XCTAssertEqual(codexRoots(sources), [own.path])
    }

    func testT3CodexFoldersSignInIsNeverReadForQuota() async throws {
        actor Transport: HermesCodexQuotaTransport {
            private(set) var calls = 0
            func fetch(_ request: URLRequest, timeout: TimeInterval) async throws -> Data {
                calls += 1
                return Data("{}".utf8)
            }
        }
        let claims: [String: Any] = ["sub": "synthetic-subject", "https://api.openai.com/auth": ["chatgpt_account_id": "synthetic-t3"]]
        let body = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let jwt = "synthetic.\(body).signature"
        try makeCodexFolder(conventionalCodex)
        try makeCodexFolder(codexShadow)
        try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": jwt, "id_token": jwt]])
            .write(to: codexShadow.appendingPathComponent("auth.json"))
        let sources = registry(environment: ["CODEX_HOME": codexShadow.path])
        XCTAssertEqual(sources.t3Sources(.codex).count, 1)
        let transport = Transport()
        let reader = HermesCodexQuotaReader(hermesRootURL: sources.primary(.hermes).root, transport: transport)
        let accounts = await reader.scanAccounts(registry: sources)
        XCTAssertEqual(accounts.count, 0, "T3 Code's Codex sign-in is not this Mac's account")
        let calls = await transport.calls
        XCTAssertEqual(calls, 0)
    }

    // MARK: Folders T3 Code's settings name (review of #197)

    private var settingsFile: URL { home.appendingPathComponent(".t3/userdata/settings.json") }

    private func writeSettings(_ instances: [String: Any], extra: [String: Any] = [:]) throws {
        try makeFolder(settingsFile.deletingLastPathComponent())
        var object = extra
        object["providerInstances"] = instances
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: settingsFile)
    }

    private var claudeWork: URL { home.appendingPathComponent("claude-work", isDirectory: true) }

    func testAClaudeFolderNamedInT3CodesSettingsIsReadAndNothingElseIsKept() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(claudeWork)
        try writeSettings([
            "claude-work": ["driver": "claudeAgent", "displayName": "Synthetic display",
                            "environment": [["name": "SYNTHETIC_SECRET", "value": "synthetic-secret-value"]],
                            "config": ["homePath": "~/claude-work", "binaryPath": "/opt/synthetic/claude"]],
        ], extra: ["githubToken": "synthetic-secret-token"])
        let sources = registry()
        XCTAssertEqual(sources.primary(.claude).root.standardizedFileURL.path, conventional.path)
        XCTAssertEqual(claudeRoots(sources), [conventional.path, claudeWork.path])
        let t3 = try XCTUnwrap(sources.t3ClaudeSources.first)
        XCTAssertEqual(t3.id, "claude:t3:claude-work")
        XCTAssertEqual(t3.label, "Claude · T3 Code · claude-work")
        XCTAssertEqual(t3.provenance, .t3Provider)
        let kept = "\(T3ProviderFolders.configured(settingsURL: settingsFile, home: home))"
            + sources.sources.map { "\($0.id) \($0.label) \($0.root.path)" }.joined()
        for secret in ["synthetic-secret", "Synthetic display", "/opt/synthetic"] {
            XCTAssertFalse(kept.contains(secret), secret)
        }
    }

    func testFoldersNamedInT3CodesSettingsAreCheckedBeforeTheyAreRead() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(claudeWork)
        try makeFolder(home.appendingPathComponent("no-projects"))
        try makeClaudeFolder(home.appendingPathComponent("other-tool"))
        try writeSettings([
            "relative": ["driver": "claudeAgent", "config": ["homePath": "claude-work"]],
            "missing": ["driver": "claudeAgent", "config": ["homePath": "~/does-not-exist"]],
            "empty": ["driver": "claudeAgent", "config": ["homePath": "  "]],
            "no-projects": ["driver": "claudeAgent", "config": ["homePath": "~/no-projects"]],
            "other-driver": ["driver": "opencode", "config": ["homePath": "~/other-tool"]],
            "bad-shape": ["driver": 7, "config": "not an object"],
            "not-an-object": "text",
            "../escape": ["driver": "claudeAgent", "config": ["homePath": "~/other-tool"]],
        ])
        XCTAssertEqual(T3ProviderFolders.configured(settingsURL: settingsFile, home: home), .init())
        XCTAssertEqual(claudeRoots(registry()), [conventional.path])
    }

    func testT3CodesSettingsAreReadOnlyAsARegularBoundedFile() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(claudeWork)
        let good: [String: Any] = ["providerInstances": ["claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]]]]
        let elsewhere = root.appendingPathComponent("settings-elsewhere.json")
        try JSONSerialization.data(withJSONObject: good).write(to: elsewhere)
        try makeFolder(settingsFile.deletingLastPathComponent())
        // A link is not followed.
        try FileManager.default.createSymbolicLink(at: settingsFile, withDestinationURL: elsewhere)
        XCTAssertEqual(T3ProviderFolders.configured(settingsURL: settingsFile, home: home), .init())
        try FileManager.default.removeItem(at: settingsFile)
        // Too big is not read.
        var big = good
        big["padding"] = String(repeating: "x", count: T3ProviderFolders.maximumSettingsBytes)
        try JSONSerialization.data(withJSONObject: big).write(to: settingsFile)
        XCTAssertEqual(T3ProviderFolders.configured(settingsURL: settingsFile, home: home), .init())
        // Not JSON is nothing.
        try Data("{ providerInstances: oops".utf8).write(to: settingsFile)
        XCTAssertEqual(T3ProviderFolders.configured(settingsURL: settingsFile, home: home), .init())
        // As T3 Code writes it, it is read.
        try JSONSerialization.data(withJSONObject: good).write(to: settingsFile)
        XCTAssertEqual(T3ProviderFolders.configured(settingsURL: settingsFile, home: home).claude.map(\.root.path), [claudeWork.path])
        // A `~/.t3` that is a link is not followed.
        let t3 = home.appendingPathComponent(".t3")
        let moved = root.appendingPathComponent("t3-moved")
        try FileManager.default.moveItem(at: t3, to: moved)
        try FileManager.default.createSymbolicLink(at: t3, withDestinationURL: moved)
        XCTAssertEqual(T3ProviderFolders.configured(settingsURL: settingsFile, home: home), .init())
    }

    func testT3CodesSettingsAreDecodedAgainOnlyWhenTheFileChanges() throws {
        try makeClaudeFolder(claudeWork)
        try writeSettings(["claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]]])
        let decodes = T3ProviderFolders.decodeCount
        XCTAssertEqual(T3ProviderFolders.configuredCached(home: home).claude.map(\.name), ["claude-work"])
        XCTAssertEqual(T3ProviderFolders.configuredCached(home: home).claude.map(\.name), ["claude-work"])
        XCTAssertEqual(T3ProviderFolders.decodeCount, decodes + 1, "an unchanged file is decoded once")
        try makeClaudeFolder(home.appendingPathComponent("claude-second"))
        try writeSettings(["claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]],
                           "claude-second": ["driver": "claudeAgent", "config": ["homePath": "~/claude-second"]]])
        XCTAssertEqual(T3ProviderFolders.configuredCached(home: home).claude.map(\.name), ["claude-second", "claude-work"])
        XCTAssertEqual(T3ProviderFolders.decodeCount, decodes + 2, "a changed file is decoded again")
        try FileManager.default.removeItem(at: settingsFile)
        XCTAssertEqual(T3ProviderFolders.configuredCached(home: home), .init())
    }

    func testAFolderThatAppearsOrGoesIsSeenWithAnUnchangedSettingsFile() throws {
        // A new account: its folder is not there yet, then has no `projects`.
        try writeSettings(["claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]],
                           "codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work"]]])
        let decodes = T3ProviderFolders.decodeCount
        XCTAssertEqual(T3ProviderFolders.configuredCached(home: home), .init())
        try makeFolder(claudeWork)
        try makeFolder(codexWork)
        XCTAssertEqual(T3ProviderFolders.configuredCached(home: home), .init(), "no projects / sessions yet")
        try makeClaudeFolder(claudeWork)
        try makeCodexFolder(codexWork)
        let found = T3ProviderFolders.configuredCached(home: home)
        XCTAssertEqual(found.claude.map(\.name), ["claude-work"])
        XCTAssertEqual(found.codex.map(\.name), ["codex-work"])
        XCTAssertEqual(claudeRoots(registry()).last, claudeWork.path, "and the registry reads it")
        // The folder goes: it is no longer listed.
        try FileManager.default.removeItem(at: claudeWork)
        XCTAssertEqual(T3ProviderFolders.configuredCached(home: home).claude, [])
        XCTAssertEqual(T3ProviderFolders.decodeCount, decodes + 1, "the settings file itself was decoded once")
    }

    // MARK: A folder set through an instance's own environment (review of #197)

    private func entry(_ name: String, _ value: String, sensitive: Bool? = false, redacted: Bool? = nil,
                       secret: Bool = false) -> [String: Any] {
        var object: [String: Any] = ["name": name, "value": value]
        if let sensitive { object["sensitive"] = sensitive }
        if let redacted { object["valueRedacted"] = redacted }
        if secret { object["secret"] = ["provider": "synthetic", "id": "synthetic-secret-reference"] }
        return object
    }

    func testAFolderSetThroughAnInstancesOwnEnvironmentIsRead() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(claudeWork)
        try makeCodexFolder(codexWork)
        try writeSettings([
            "claude-env": ["driver": "claudeAgent", "environment": [
                entry("SYNTHETIC_TOKEN", "synthetic-secret-token", sensitive: true),
                entry("CLAUDE_CONFIG_DIR", "~/claude-work"),
                entry("OTHER", "synthetic-secret-plain"),
            ]],
            "codex-env": ["driver": "codex", "config": ["homePath": ""], "environment": [entry("CODEX_HOME", codexWork.path)]],
        ])
        let declared = T3ProviderFolders.declared(settingsURL: settingsFile, home: home)
        XCTAssertEqual(declared, [.init(name: "claude-env", driver: "claudeAgent", path: "~/claude-work"),
                                  .init(name: "codex-env", driver: "codex", path: codexWork.path)])
        let sources = registry()
        XCTAssertEqual(claudeRoots(sources), [conventional.path, claudeWork.path])
        XCTAssertEqual(sources.t3Sources(.codex).map(\.id), ["codex:t3:codex-env"])
        let everything = "\(declared) \(String(reflecting: declared)) \(T3ProviderFolders.configuredCached(home: home))"
            + sources.sources.map { "\($0.id) \($0.label) \($0.root.path)" }.joined()
        XCTAssertFalse(everything.contains("synthetic-secret"), "no other entry's value is kept")
    }

    func testT3CodesOrderBetweenTheFolderSettingAndTheEnvironment() throws {
        try makeClaudeFolder(claudeWork)
        try makeClaudeFolder(home.appendingPathComponent("claude-env"))
        try makeClaudeFolder(home.appendingPathComponent("claude-later"))
        try writeSettings([
            // The folder setting wins over the environment, as in T3 Code.
            "setting-wins": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"],
                             "environment": [entry("CLAUDE_CONFIG_DIR", "~/claude-env")]],
            // A later entry of the same name replaces an earlier one.
            "later-wins": ["driver": "claudeAgent",
                           "environment": [entry("CLAUDE_CONFIG_DIR", "~/claude-env"), entry("CLAUDE_CONFIG_DIR", "~/claude-later")]],
            // An entry that is not read (sensitive, redacted, a secret
            // reference) leaves no folder, also over an earlier one.
            "sensitive": ["driver": "claudeAgent", "environment": [entry("CLAUDE_CONFIG_DIR", "~/claude-env", sensitive: true)]],
            "redacted": ["driver": "claudeAgent", "environment": [entry("CLAUDE_CONFIG_DIR", "~/claude-env", redacted: true)]],
            "secret": ["driver": "claudeAgent", "environment": [entry("CLAUDE_CONFIG_DIR", "", sensitive: nil, secret: true)]],
            "unread-last": ["driver": "claudeAgent", "environment": [entry("CLAUDE_CONFIG_DIR", "~/claude-env"),
                                                                      entry("CLAUDE_CONFIG_DIR", "~/claude-env", sensitive: true)]],
            // Only the variable of the instance's own tool.
            "wrong-variable": ["driver": "claudeAgent", "environment": [entry("CODEX_HOME", "~/claude-env")]],
            "codex-wrong": ["driver": "codex", "environment": [entry("CLAUDE_CONFIG_DIR", "~/claude-env")]],
            "bad-shape": ["driver": "claudeAgent", "environment": ["not an entry", ["name": 3], entry("CLAUDE_CONFIG_DIR", "~/claude-later")]],
        ])
        let declared = T3ProviderFolders.declared(settingsURL: settingsFile, home: home)
        XCTAssertEqual(declared.map { "\($0.name)=\($0.path)" },
                       ["bad-shape=~/claude-later", "later-wins=~/claude-later", "setting-wins=~/claude-work"])
    }

    func testAFolderNamedTwiceIsReadOnceAndThePrimaryIsNeverAnExtra() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        try writeSettings([
            "same-as-discovered": ["driver": "claudeAgent", "config": ["homePath": t3Claude.path]],
            "same-as-primary": ["driver": "claudeAgent", "config": ["homePath": "~/.claude"]],
            "codex-primary": ["driver": "codex", "config": ["homePath": "~/.codex"]],
        ])
        try makeCodexFolder(conventionalCodex)
        let sources = registry()
        XCTAssertEqual(claudeRoots(sources), [conventional.path, t3Claude.path])
        XCTAssertEqual(sources.t3ClaudeSources.map(\.id), ["claude:t3:claude-instance"])
        XCTAssertEqual(codexRoots(sources), [conventionalCodex.path])
    }

    func testACodexFolderNamedInT3CodesSettingsIsReadForUsageOnce() throws {
        try makeCodexFolder(conventionalCodex)
        try makeCodexFolder(codexWork)
        try writeRollout(in: conventionalCodex, thread: "0194c0de-0000-4000-8000-000000000004", output: 5)
        try writeRollout(in: codexWork, thread: "0194c0de-0000-4000-8000-000000000004", output: 5)
        try writeRollout(in: codexWork, thread: "0194c0de-0000-4000-8000-000000000005", output: 9)
        try writeSettings([
            "codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work", "shadowHomePath": "~/codex-shadow"]],
        ])
        let sources = registry()
        XCTAssertEqual(sources.primary(.codex).root.standardizedFileURL.path, conventionalCodex.path)
        XCTAssertEqual(codexRoots(sources), [conventionalCodex.path, codexWork.path])
        XCTAssertEqual(sources.t3Sources(.codex).map(\.label), ["Codex · T3 Code · codex-work"])
        let store = try openStore()
        defer { store.close() }
        _ = importer(sources).runRound(store: store, nowMs: nowMs)
        XCTAssertEqual(try codexOutputTokens(), 14)
    }

    func testAClaudeFolderNamedInT3CodesSettingsIsReadByTheLinuxCollector() throws {
        let (processes, main, _) = try liveHome()
        // T3 Code's folder moves out of `providers`; the settings name it.
        try FileManager.default.moveItem(at: t3Claude, to: claudeWork)
        try writeSettings(["claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]]])
        let t3 = "c1940000-0000-4000-8000-0000000000b2"
        let collector = ClaudeCodeCollector(
            sources: SourceRegistry(environment: [:], homeURL: home, health: { _ in .found }, profileNames: { _ in [] },
                                    fileExists: { _ in false }, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] }),
            timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(Set(try collector.collect(processes: processes, now: liveNow).sessions.map(\.id)), [main, t3])
    }

    // MARK: The sessions listing both Mac scans share (review of #197)

    func testEveryClaudeFolderIsListedAndANameOnlyOnce() {
        let listing = ClaudeSessionListing.merge(
            primary: ["1.json", "notes.txt"], primaryIsMissing: { XCTFail("not asked"); return false },
            additional: [("/t3/a", ["3.json", "1.json", "x.tmp"]), ("/t3/b", nil), ("/t3/c", ["2.json"])])
        XCTAssertEqual(listing?.files, ["1.json", "notes.txt", "3.json", "2.json"])
        XCTAssertEqual(listing?.fileHomes, ["3.json": "/t3/a", "2.json": "/t3/c"])
    }

    func testAMissingPrimarySessionsFolderIsEmptyOnlyWithT3CodesFolders() {
        // With T3 Code's folders: a verified-missing primary folder is empty.
        XCTAssertEqual(ClaudeSessionListing.merge(primary: nil, primaryIsMissing: { true }, additional: [("/t3/a", ["9.json"])]),
                       .init(files: ["9.json"], fileHomes: ["9.json": "/t3/a"]))
        // An unreadable (not missing) primary folder stays unread.
        XCTAssertNil(ClaudeSessionListing.merge(primary: nil, primaryIsMissing: { false }, additional: [("/t3/a", ["9.json"])]))
        // Without them: exactly as before, nothing is trusted.
        XCTAssertNil(ClaudeSessionListing.merge(primary: nil, primaryIsMissing: { XCTFail("not asked"); return true }, additional: []))
        XCTAssertEqual(ClaudeSessionListing.merge(primary: ["1.json"], primaryIsMissing: { false }, additional: []),
                       .init(files: ["1.json"], fileHomes: [:]))
    }

    // MARK: A name in two folders (review 3)

    /// The Mac's record reader in miniature: records by path, each with its
    /// pid and start. `fullScanCache` is the full scan's last good record of
    /// each file (keyed by path, as the Mac's cache now is); `memory` is the
    /// shared memory of colliding records both scans keep.
    private struct Records {
        struct Record { let pid: Int; let startedAt: Date }
        var data: [String: Data] = [:]
        var fullScanCache: [String: Record] = [:]
        var memory = ClaudeSessionCollisionRecords<Record>()
        var alive: Set<Int> = [41, 7]
        var reads: [String] = []

        static func path(_ home: String?, _ file: String) -> String { "\(home ?? "/primary")/sessions/\(file)" }

        mutating func put(_ home: String?, _ file: String, pid: Int, started: TimeInterval) {
            let json: [String: Any] = ["pid": pid, "sessionId": "s-\(home ?? "primary")", "startedAt": started * 1000]
            data[Self.path(home, file)] = try! JSONSerialization.data(withJSONObject: json)
        }

        func read(_ path: String) -> ClaudeSessionRecordRead<Record> {
            ClaudeSessionRecordRules.read(data[path]) { json -> Record? in
                guard let pid = json["pid"] as? Int, let ms = json["startedAt"] as? Double else { return nil }
                return Record(pid: pid, startedAt: Date(timeIntervalSince1970: ms / 1000))
            }
        }

        /// The usable record's start, as the Mac's `sessionRecordStart`.
        mutating func start(_ home: String?, _ file: String) -> Date? {
            let path = Self.path(home, file)
            reads.append(path)
            let alive = self.alive
            return memory.usableRecord(path: path, read: read(path), fallback: fullScanCache[path],
                                       isAlive: { alive.contains($0.pid) })?.startedAt
        }

        /// One listing, as the Mac's `claudeSessionListing`.
        mutating func merge(_ primary: [String]?, _ additional: [(home: String, files: [String]?)]) -> ClaudeSessionListing.Listing? {
            var colliding = Set<String>()
            let listing = ClaudeSessionListing.merge(primary: primary, primaryIsMissing: { false }, additional: additional,
                                                     startedAt: { home, file in
                colliding.insert(Self.path(home, file))
                return self.start(home, file)
            })
            if listing != nil { memory.keep(only: colliding) }
            return listing
        }
    }

    func testAStalePrimaryRecordGivesWayToTheLiveT3Record() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 1_000)
        records.put("/t3/a", "41.json", pid: 41, started: 9_000)
        let listing = records.merge(["41.json"], [("/t3/a", ["41.json"])])
        XCTAssertEqual(listing?.files, ["41.json"], "listed once")
        XCTAssertEqual(listing?.fileHomes, ["41.json": "/t3/a"], "the record that started last names the pid")
    }

    func testAStaleT3RecordGivesWayToTheLivePrimaryRecord() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 9_000)
        records.put("/t3/a", "41.json", pid: 41, started: 1_000)
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, [:])
    }

    func testATieOrNoReadableStartKeepsThePrimaryFolder() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 5_000)
        records.put("/t3/a", "41.json", pid: 41, started: 5_000)
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, [:], "a tie")
        var unreadable = Records()
        unreadable.data[Records.path(nil, "41.json")] = Data()
        unreadable.data[Records.path("/t3/a", "41.json")] = Data("{\"pid\":".utf8)
        XCTAssertEqual(unreadable.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, [:], "neither readable")
    }

    func testWhenOnlyOneRecordIsReadableItWins() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 9_000)
        records.data[Records.path("/t3/a", "41.json")] = Data()
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, [:])
        var t3Only = Records()
        t3Only.data[Records.path(nil, "41.json")] = Data("{\"pid\": 41, \"startedAt\"".utf8)
        t3Only.put("/t3/a", "41.json", pid: 41, started: 1_000)
        XCTAssertEqual(t3Only.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, ["41.json": "/t3/a"],
                       "the primary record mid-rewrite with no last good record of its own")
    }

    func testThreeFoldersTheLatestStartWinsAndATieKeepsTheEarlierFolder() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 1_000)
        records.put("/t3/a", "41.json", pid: 41, started: 5_000)
        records.put("/t3/b", "41.json", pid: 41, started: 9_000)
        records.put("/t3/b", "7.json", pid: 7, started: 3_000)
        let additional: [(home: String, files: [String]?)] = [("/t3/a", ["41.json"]), ("/t3/b", ["41.json", "7.json"])]
        let listing = records.merge(["41.json"], additional)
        XCTAssertEqual(listing?.files, ["41.json", "7.json"])
        XCTAssertEqual(listing?.fileHomes, ["41.json": "/t3/b", "7.json": "/t3/b"])
        records.put("/t3/b", "41.json", pid: 41, started: 5_000)
        XCTAssertEqual(records.merge(["41.json"], additional)?.fileHomes["41.json"], "/t3/a", "a tie between T3 folders")
    }

    func testNoCollisionReadsNoRecord() {
        let listing = ClaudeSessionListing.merge(
            primary: ["1.json", "2.json"], primaryIsMissing: { false },
            additional: [("/t3/a", ["3.json"]), ("/t3/b", ["4.json", "5.txt"])],
            startedAt: { home, file in XCTFail("read \(home ?? "primary") \(file)"); return nil })
        XCTAssertEqual(listing?.files, ["1.json", "2.json", "3.json", "4.json"])
        XCTAssertEqual(listing?.fileHomes, ["3.json": "/t3/a", "4.json": "/t3/b"])
    }

    /// Pass 1: only the stale primary record. Pass 2: a T3 Code session took
    /// the pid. Pass 3: its record is caught mid-rewrite and keeps its own
    /// last good record, so the row does not flip back. Pass 4: a scanner that
    /// never read the T3 record completely does not borrow the primary one.
    func testTheWinnerChangesBetweenPassesAndAMidRewriteDoesNotFlipItBack() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 1_000)
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", [])])?.fileHomes, [:])
        XCTAssertEqual(records.reads, [], "one folder: nothing read")

        records.put("/t3/a", "41.json", pid: 41, started: 9_000)
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, ["41.json": "/t3/a"])

        records.data[Records.path("/t3/a", "41.json")] = Data("{\"pid\": 41,".utf8)
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, ["41.json": "/t3/a"],
                       "mid-rewrite: its own last good record")

        var fresh = Records()
        fresh.data = records.data
        XCTAssertEqual(fresh.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, [:],
                       "no last good record of its own: the readable one wins this pass")
        XCTAssertNil(fresh.memory.lastGood(Records.path("/t3/a", "41.json")))
    }

    // MARK: The one-second pass keeps the newer record (review 4)

    /// The fast pass alone sees the newer T3 record (no full scan has cached
    /// it), then catches it mid-rewrite: the listing and the record read both
    /// fall back to that file's own record, never the stale primary one.
    func testANewerRecordSeenOnlyByTheFastPassSurvivesAMidRewrite() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 1_000)
        records.put("/t3/a", "41.json", pid: 41, started: 9_000)
        let t3Path = Records.path("/t3/a", "41.json")
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, ["41.json": "/t3/a"])
        XCTAssertTrue(records.fullScanCache.isEmpty, "no full scan yet")
        XCTAssertEqual(records.memory.lastGood(t3Path)?.startedAt, Date(timeIntervalSince1970: 9_000))
        records.data[t3Path] = Data()
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, ["41.json": "/t3/a"])
        // The fast pass's record read of the winner (`lastGoodSessionRecord`).
        let usable = ClaudeSessionRecordRules.usableRecord(records.read(t3Path),
                                                           lastGood: records.memory.lastGood(t3Path) ?? records.fullScanCache[t3Path],
                                                           isAlive: { records.alive.contains($0.pid) })
        XCTAssertEqual(usable?.startedAt, Date(timeIntervalSince1970: 9_000), "the T3 record, not the primary one")
        // A later complete read by either scan replaces it.
        records.memory.update(t3Path, with: .init(pid: 41, startedAt: Date(timeIntervalSince1970: 9_500)))
        XCTAssertEqual(records.memory.lastGood(t3Path)?.startedAt, Date(timeIntervalSince1970: 9_500))
        records.memory.update("/elsewhere/sessions/41.json", with: .init(pid: 41, startedAt: Date()))
        XCTAssertEqual(records.memory.paths, [Records.path(nil, "41.json"), t3Path], "only colliding files are kept")
    }

    func testAKeptRecordIsForgottenWhenItsFileGoesOrStopsColliding() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 1_000)
        records.put("/t3/a", "41.json", pid: 41, started: 9_000)
        let t3Path = Records.path("/t3/a", "41.json")
        _ = records.merge(["41.json"], [("/t3/a", ["41.json"])])
        XCTAssertNotNil(records.memory.lastGood(t3Path))
        // Still listed, but the file is gone by the time it is read.
        records.data[t3Path] = nil
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, [:])
        XCTAssertNil(records.memory.lastGood(t3Path))
        // No longer listed: the name no longer collides and nothing is kept.
        records.put("/t3/a", "41.json", pid: 41, started: 9_000)
        _ = records.merge(["41.json"], [("/t3/a", ["41.json"])])
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", [])])?.fileHomes, [:])
        XCTAssertEqual(records.memory.paths, [])
        // An unreadable primary listing changes nothing kept.
        _ = records.merge(["41.json"], [("/t3/a", ["41.json"])])
        XCTAssertNil(records.merge(nil, [("/t3/a", ["41.json"])]))
        XCTAssertNotNil(records.memory.lastGood(t3Path))
    }

    func testAKeptRecordDoesNotOutliveItsProcess() {
        var records = Records()
        records.put(nil, "41.json", pid: 41, started: 1_000)
        records.put("/t3/a", "41.json", pid: 41, started: 9_000)
        let t3Path = Records.path("/t3/a", "41.json")
        _ = records.merge(["41.json"], [("/t3/a", ["41.json"])])
        records.data[t3Path] = Data("{".utf8)
        records.alive = []
        XCTAssertEqual(records.merge(["41.json"], [("/t3/a", ["41.json"])])?.fileHomes, [:],
                       "a mid-rewrite record of a process that ended does not stand in")
        XCTAssertNil(records.memory.lastGood(t3Path))
    }
}
