@testable import ClaudeVisualizerCore
import Foundation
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
        let plain = SourceRegistry(environment: [:], homeURL: home, t3ClaudeHomes: { _ in [] })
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
                                     profileNames: { _ in [] }, fileExists: { _ in false }, t3ClaudeHomes: { _ in [] })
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
                                     t3ClaudeHomes: { _ in [] })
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
                                    fileExists: { _ in false }, t3ClaudeHomes: { _ in [] }),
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
        XCTAssertEqual(AppControlDoctor.sourcesCheck(registry()).summary, "Claude Code: reading ~/.claude.")
        try makeClaudeFolder(t3Claude)
        let check = AppControlDoctor.sourcesCheck(registry())
        XCTAssertEqual(check.area, "sources")
        XCTAssertEqual(check.status, "ok")
        XCTAssertTrue(check.summary.contains("1 T3 Code folder"), check.summary)
        XCTAssertFalse(check.summary.contains(root.path), "no path")
        XCTAssertFalse(check.summary.contains("claude-instance"), "no folder name")
        XCTAssertTrue(DoctorCheck.areas.contains("sources"))
        XCTAssertTrue(VisualizerDoctor.appAreas.contains("sources"))
    }
}
