#if os(macOS)
import XCTest
import Foundation
import Darwin
import Observation
import SQLite3
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class SessionScanChangeTests: XCTestCase {
    @Observable final class Input { var tokens = 1 }
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("scan-150-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func sql(_ url: URL, _ text: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    private func sleeper(at executable: URL, input: URL? = nil) throws -> Process {
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: executable.path) {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["60"]
        process.standardInput = try input.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    func testKernelDescriptorsNoticeOpenCloseOnExistingProcess() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rollout-new.jsonl")
        try Data("{}\n".utf8).write(to: file)
        let pid = Int(getpid())
        let original = try XCTUnwrap(CodexProviderScanService.openVnodePaths(pid: pid))
        XCTAssertFalse(original.contains { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == file.resolvingSymlinksInPath() })
        let handle = try FileHandle(forReadingFrom: file)
        for _ in 0..<20 {
            XCTAssertTrue(try XCTUnwrap(CodexProviderScanService.openVnodePaths(pid: pid)).contains { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == file.resolvingSymlinksInPath() })
        }
        try handle.close()
        XCTAssertFalse(try XCTUnwrap(CodexProviderScanService.openVnodePaths(pid: pid)).contains { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == file.resolvingSymlinksInPath() })
    }

    func testCodexNewRolloutAndProcessExitPublishWithoutProbeChildren() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = SourceRegistry(environment: [:], homeURL: root)
        let codexRoot = registry.primary(.codex).root
        let sessions = codexRoot.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let firstFile = sessions.appendingPathComponent("rollout-first.jsonl")
        let nextFile = sessions.appendingPathComponent("rollout-next.jsonl")
        try Data("{}\n".utf8).write(to: firstFile)
        try Data("{}\n".utf8).write(to: nextFile)
        let executable = codexRoot.appendingPathComponent("packages/standalone/current/bin/codex")
        let first = try sleeper(at: executable, input: firstFile)
        defer { if first.isRunning { kill(first.processIdentifier, SIGKILL); first.waitUntilExit() } }
        let service = CodexProviderScanService(registryReader: { registry })
        let roots = CodexSessionRoots(registry: registry)
        XCTAssertEqual(roots.all, [sessions.path], "no T3 Code folders: the primary folder alone")
        func table(_ processes: [Process]) -> [ProcessTableEntry] {
            processes.map { .init(pid: Int($0.processIdentifier), effectiveUID: UInt32(getuid()), name: "codex") }
        }
        // nil is the documented "unavailable, retry next poll" answer. A freshly
        // copied fixture binary can be briefly unreadable while macOS assesses
        // its first launch, so retry only nil. A wrong answer still fails.
        func available(_ processes: [Process]) async -> (openPaths: Set<String>, ownerPids: [String: Int], visiblePaths: [String])? {
            let end = Date().addingTimeInterval(10)
            while true {
                let scan = await service.rolloutSelection(roots: roots, listed: [sessions.path], previousSessionIds: [], processTable: table(processes))
                if scan != nil || Date() >= end { return scan }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        for _ in 0..<20 {
            let scan = await available([first])
            XCTAssertEqual(scan?.ownerPids, [firstFile.path: Int(first.processIdentifier)])
            XCTAssertEqual(scan?.openPaths, [firstFile.path])
        }
        let next = try sleeper(at: executable, input: nextFile)
        defer { if next.isRunning { next.terminate(); next.waitUntilExit() } }
        let changed = await available([first, next])
        XCTAssertEqual(changed?.openPaths, [firstFile.path, nextFile.path])
        kill(first.processIdentifier, SIGKILL); first.waitUntilExit()
        if next.isRunning { kill(next.processIdentifier, SIGKILL); next.waitUntilExit() }
        let exited = await service.rolloutSelection(roots: roots, listed: [sessions.path], previousSessionIds: [], processTable: [])
        XCTAssertEqual(exited?.openPaths, [], "exited owners are removed on the very next round")
        let unavailable = await service.rolloutSelection(roots: roots, listed: [sessions.path], previousSessionIds: [], processTable: nil)
        XCTAssertNil(unavailable, "unavailable is not verified absence")
    }

    /// #194: a rollout open in T3 Code's own Codex folder is found, with the
    /// right owner pid, alongside the primary folder's; the executable is
    /// still trusted only from the primary install location.
    func testCodexRolloutOpenInAT3CodeFolderIsFound() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = SourceRegistry(environment: [:], homeURL: root)
        let codexRoot = registry.primary(.codex).root
        let sessions = codexRoot.appendingPathComponent("sessions")
        let t3Sessions = root.appendingPathComponent(".t3/userdata/providers/codex/work/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: t3Sessions, withIntermediateDirectories: true)
        let primaryFile = sessions.appendingPathComponent("rollout-primary.jsonl")
        let t3File = t3Sessions.appendingPathComponent("rollout-t3.jsonl")
        try Data("{}\n".utf8).write(to: primaryFile)
        try Data("{}\n".utf8).write(to: t3File)
        let executable = codexRoot.appendingPathComponent("packages/standalone/current/bin/codex")
        let inPrimary = try sleeper(at: executable, input: primaryFile)
        defer { if inPrimary.isRunning { kill(inPrimary.processIdentifier, SIGKILL); inPrimary.waitUntilExit() } }
        let inT3 = try sleeper(at: executable, input: t3File)
        defer { if inT3.isRunning { kill(inT3.processIdentifier, SIGKILL); inT3.waitUntilExit() } }
        let service = CodexProviderScanService(registryReader: { registry })
        let roots = CodexSessionRoots(primary: sessions.path, additional: [t3Sessions.path])
        let listed = [sessions.path, t3Sessions.path]
        let processTable = [inPrimary, inT3].map {
            ProcessTableEntry(pid: Int($0.processIdentifier), effectiveUID: UInt32(getuid()), name: "codex")
        }
        // nil is "unavailable, retry"; see the test above.
        var scan: (openPaths: Set<String>, ownerPids: [String: Int], visiblePaths: [String])?
        let end = Date().addingTimeInterval(10)
        while scan == nil, Date() < end {
            scan = await service.rolloutSelection(roots: roots, listed: listed, previousSessionIds: [], processTable: processTable)
            if scan == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertEqual(scan?.ownerPids, [primaryFile.path: Int(inPrimary.processIdentifier),
                                         t3File.path: Int(inT3.processIdentifier)])
        XCTAssertEqual(scan?.openPaths, [primaryFile.path, t3File.path])
        XCTAssertFalse(roots.feedsAccount(t3File.path), "a T3 Code rollout never feeds the account")
        XCTAssertTrue(roots.feedsAccount(primaryFile.path))
        let primaryOnly = await service.rolloutSelection(roots: roots, listed: [sessions.path], previousSessionIds: [], processTable: processTable)
        if let primaryOnly {
            XCTAssertEqual(primaryOnly.ownerPids, [primaryFile.path: Int(inPrimary.processIdentifier)],
                           "a folder not listed this pass is not matched")
        }
    }

    @MainActor
    func testOpenCodeUnchangedRoundsChangeAndExit() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("opencode.db")
        let now = Date()
        let at = Int64(now.timeIntervalSince1970 * 1000)
        try sql(db, """
        CREATE TABLE session(id TEXT PRIMARY KEY,parent_id TEXT,title TEXT,directory TEXT,agent TEXT,model TEXT,cost REAL,
          tokens_input INTEGER,tokens_output INTEGER,tokens_reasoning INTEGER,tokens_cache_read INTEGER,tokens_cache_write INTEGER,
          time_created INTEGER,time_updated INTEGER,time_archived INTEGER);
        INSERT INTO session VALUES('one',NULL,'Before','/fixture','build','openai/gpt-test',1,100,10,0,0,0,\(at-10000),\(at),NULL);
        """)
        let process = try sleeper(at: root.appendingPathComponent("opencode"))
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let table = [ProcessTableEntry(pid: Int(process.processIdentifier), effectiveUID: UInt32(getuid()), name: "opencode")]
        let registry = SourceRegistry(environment: [:], homeURL: root)
        let service = OpenCodeProviderScanService(databaseURL: db, registryReader: { registry })
        let week = WeeklyCalendar.mondayWeekStart(containing: now)
        let first = await service.scan(weekStart: week, now: now, processTable: table)
        XCTAssertEqual(first.roots.map(\.title), ["Before"])
        let count = await service.assemblyCount
        for round in 1...20 {
            let scan = await service.scan(weekStart: week, now: now.addingTimeInterval(Double(round)), processTable: table)
            XCTAssertEqual(scan.revision, first.revision)
            XCTAssertEqual(scan.roots, first.roots)
        }
        let unchanged = await service.assemblyCount
        XCTAssertEqual(unchanged, count)
        try sql(db, "UPDATE session SET title='After',tokens_input=200,time_updated=\(at+21000);")
        let changed = await service.scan(weekStart: week, now: now.addingTimeInterval(21), processTable: table)
        XCTAssertEqual(changed.roots.map(\.title), ["After"])
        XCTAssertEqual(changed.revision, first.revision + 1)
        XCTAssertEqual(OpenCodeProviderScanService.materialize(changed, now: changed.observedAt).count, 1)
        process.terminate(); process.waitUntilExit()
        let exited = await service.scan(weekStart: week, now: now.addingTimeInterval(22), processTable: [])
        XCTAssertTrue(exited.roots.isEmpty)
        XCTAssertEqual(exited.revision, changed.revision + 1)
        let unknown = await service.scan(weekStart: week, now: now.addingTimeInterval(23), processTable: nil)
        XCTAssertFalse(unknown.processObservationIsAuthoritative)
        XCTAssertTrue(OpenCodeProviderScanService.materialize(unknown, now: unknown.observedAt).allSatisfy { !$0.hasAuthoritativeOperationalStatus })
    }

    func testMissingOpenCodeDatabaseDoesNotReassembleUnchangedRounds() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = SourceRegistry(environment: [:], homeURL: root)
        let service = OpenCodeProviderScanService(databaseURL: root.appendingPathComponent("missing.db"), registryReader: { registry })
        let now = Date()
        let week = WeeklyCalendar.mondayWeekStart(containing: now)
        let first = await service.scan(weekStart: week, now: now, processTable: [])
        for round in 1...20 {
            let next = await service.scan(weekStart: week, now: now.addingTimeInterval(Double(round)), processTable: [])
            XCTAssertEqual(next.revision, first.revision)
            XCTAssertFalse(next.wasReadable)
        }
        let count = await service.assemblyCount
        XCTAssertEqual(count, 1)
    }

    // #150 review 3: stable absence is keyed by the week, so the caller's Monday
    // rollover (archive + reset) runs even when the database stays absent.
    func testMissingOpenCodeDatabaseAdvancesTheRevisionAcrossMonday() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = SourceRegistry(environment: [:], homeURL: root)
        let service = OpenCodeProviderScanService(databaseURL: root.appendingPathComponent("missing.db"), registryReader: { registry })
        let now = Date()
        let week = WeeklyCalendar.mondayWeekStart(containing: now)
        let nextWeek = WeeklyCalendar.mondayWeekStart(containing: week.addingTimeInterval(8 * 86_400))
        let first = await service.scan(weekStart: week, now: now, processTable: [])
        let sameWeek = await service.scan(weekStart: week, now: now.addingTimeInterval(1), processTable: [])
        XCTAssertEqual(sameWeek.revision, first.revision)
        let monday = await service.scan(weekStart: nextWeek, now: nextWeek, processTable: [])
        XCTAssertNotEqual(monday.revision, first.revision, "a new week is a new generation even without a database")
        let settled = await service.scan(weekStart: nextWeek, now: nextWeek.addingTimeInterval(3), processTable: [])
        XCTAssertEqual(settled.revision, monday.revision, "unchanged rounds inside the new week stay settled")
    }

    // #150 review 4: a supported OpenCode executable whose path cannot be read
    // is unknown evidence under every supported name; unrelated exits are not.
    func testUnreadableSupportedOpenCodeExecutableIsUnknownUnderEverySupportedName() {
        let gone = Int(Int32.max) - 1   // no such process: proc_pidpath fails
        for name in ["opencode", "OpenCode", "opencode-1.18.30", "opencode-darwin-", "opencode-darwin-arm64"] {
            let table = [ProcessTableEntry(pid: gone, effectiveUID: UInt32(getuid()), name: name)]
            XCTAssertNil(OpenCodeProcessReader.runningProcesses(processTable: table), "\(name) with an unreadable path is unknown")
        }
        for name in ["unrelated", "opencode-provider"] {
            let table = [ProcessTableEntry(pid: gone, effectiveUID: UInt32(getuid()), name: name)]
            XCTAssertEqual(OpenCodeProcessReader.runningProcesses(processTable: table)?.isEmpty, true,
                           "an unrelated process exiting is a verified empty observation")
        }
    }

    func testFailedKernelDescriptorReadIsUnavailable() {
        XCTAssertNil(CodexProviderScanService.openVnodePaths(pid: Int(Int32.max)))
    }

    @MainActor
    func testObservationInvalidationIsSynchronousBeforeExpensiveExport() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("state.json")
        let exporter = ExternalStateExporter(outputURL: output, skipsUnchangedExports: true)
        let input = Input()
        let invalidation = ScanInvalidation()
        func export() {
            guard invalidation.isDirty else { return }
            invalidation.clear()
            withObservationTracking {
                exporter.export(claudeSessions: [], codexSessions: [], claudeRateLimits: nil, codexRateLimits: nil,
                                claudeWeekly: .init(tokens: input.tokens, costUSD: 0, activeSeconds: 0),
                                codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
            } onChange: { invalidation.markDirty() }
        }
        export()
        let original = try Data(contentsOf: output)
        let stamp = ScanInputStamp.file(output)
        for _ in 0..<20 { export() }
        XCTAssertEqual(exporter.inputKeyCount, 1)
        XCTAssertEqual(exporter.buildCount, 1)
        XCTAssertEqual(ScanInputStamp.file(output), stamp, "zero extra writes")
        input.tokens = 2
        XCTAssertTrue(invalidation.isDirty, "no task/actor hop that could lose the current scan's publication")
        export()
        XCTAssertEqual(exporter.inputKeyCount, 2)
        XCTAssertEqual(exporter.buildCount, 2)
        XCTAssertNotEqual(try Data(contentsOf: output), original)
    }
}
#endif
