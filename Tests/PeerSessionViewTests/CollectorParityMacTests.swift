#if os(macOS)
import Darwin
import Foundation
import SQLite3
import XCTest
import ClaudeVisualizerCore
import VisualizerTestSupport
@testable import ClaudeVisualizer

/// #171, the macOS half: the shared sample home (`CollectorParityHome`) read
/// by the app's own `SessionScanner` (Claude Code and Codex rows) and its
/// Claude Code / Codex usage lane (the ledger it writes), checked against
/// `Tests/Fixtures/collector-parity/expected.json`. The Linux half
/// (`CollectorLinuxTests/CollectorParityLinuxTests`) reads the same sample
/// through the collector and checks the same file.
///
/// The scanner runs in a child test process whose home folder is a
/// disposable folder (as `WeeklyPriceInvalidationTests` does): it never sees
/// the owner's coding tools, preferences, ledger or installed app. Live
/// sessions are real processes: a copy of `sleep` per Claude record, and one
/// per Codex rollout at Codex's trusted path holding that rollout open.
final class CollectorParityMacTests: XCTestCase {
    private static let marker = "VISUALIZER_COLLECTOR_PARITY_HOME"

    @MainActor
    func testAppScannerReadsTheSharedSampleAsExpected() async throws {
        guard let isolated = ProcessInfo.processInfo.environment[Self.marker] else {
            try await runIsolatedChild()
            return
        }
        XCTAssertEqual(FileManager.default.homeDirectoryForCurrentUser.path, isolated)
        guard FileManager.default.homeDirectoryForCurrentUser.path == isolated else { return }
        try await readSample(home: URL(fileURLWithPath: isolated, isDirectory: true))
    }

    private func runIsolatedChild() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("collector-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["-XCTest", "PeerSessionViewTests.CollectorParityMacTests/testAppScannerReadsTheSharedSampleAsExpected",
                             Bundle(for: Self.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment.filter {
            ["PATH", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH", "TZ"].contains($0.key)
        }
        let tmp = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        environment["TMPDIR"] = tmp.path + "/"
        environment[Self.marker] = home.path
        environment["HOME"] = home.path
        environment["CFFIXED_USER_HOME"] = home.path
        environment["HERMES_HOME"] = home.appendingPathComponent(".hermes").path
        process.environment = environment
        // Inherit output so a failure keeps the child's exact assertions.
        try process.run()
        while process.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(process.terminationStatus, 0, "isolated collector-parity scanner run")
    }

    @MainActor
    private func readSample(home: URL) async throws {
        let fixture = CollectorParityHome(home: home)
        defer { fixture.removeScratch() }
        try fixture.build()
        // Copying a signed Apple system executable to the fixture path can
        // leave two short-lived zombies. Build an ordinary test program so
        // proc_pidpath and the descriptor scan see real, live processes.
        let source = home.appendingPathComponent("sleeper.c")
        let binary = home.appendingPathComponent("sleeper")
        try "#include <unistd.h>\nint main(void) { sleep(300); return 0; }\n"
            .write(to: source, atomically: true, encoding: .utf8)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compiler.arguments = [source.path, "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else { return XCTFail("Could not build the Codex test process") }
        try fixture.installCodexExecutable(copying: binary)

        var processes: [Process] = []
        defer {
            for process in processes where process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        func launch(_ executable: URL, input: URL?) throws -> Process {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["300"]
            process.standardInput = try input.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            processes.append(process)
            return process
        }
        var pids: [String: Int32] = [:]
        for record in fixture.claudeRecords {
            pids[record.sessionId] = try launch(URL(fileURLWithPath: "/bin/sleep"), input: nil).processIdentifier
        }
        try fixture.writeClaudeRecords(pids: pids)
        for rollout in fixture.codexRollouts {
            _ = try launch(fixture.codexExecutable, input: rollout)
        }
        try await Task.sleep(for: .milliseconds(250))
        guard processes.allSatisfy(\.isRunning) else { return XCTFail("A sample session process quit at startup") }

        let scanner = SessionScanner()
        defer { scanner.stopPolling() }

        // Rows: wait for both tools' roots, then for two equal readings a full
        // scan apart (grouped children attach in the full scan).
        let expected: CollectorParity.Expected
        do { expected = try CollectorParity.load() } catch { return XCTFail("\(error)") }
        let wanted = Set(expected.expected.keys.filter { $0.hasSuffix(".roots") })
        var rows: [String: String] = [:]
        let rowsDeadline = Date().addingTimeInterval(60)
        while Date() < rowsDeadline {
            let reading = CollectorParity.flatten(rows: Self.rows(scanner), usage: [])
            if wanted.isSubset(of: Set(reading.keys)), reading == rows { break }
            rows = reading
            try await Task.sleep(for: .seconds(4))
        }

        for tool in ["claude", "codex"] where rows["\(tool).roots"] == nil {
            print("collector-parity mac: no \(tool) rows after 60 s. \(await Self.discoveryReport(fixture))")
        }

        // Usage: the scanner's ledger lane starts 20 s after launch; wait for
        // facts of both tools, then for two equal readings.
        let ledger = home.appendingPathComponent(String(UsageLedgerStore.reservedLivePath.dropFirst(2))).path
        var usage: [ParityUsage] = []
        var previous: [String: String] = [:]
        let usageDeadline = Date().addingTimeInterval(120)
        while Date() < usageDeadline {
            try await Task.sleep(for: .seconds(3))
            guard FileManager.default.fileExists(atPath: ledger), let facts = try? Self.usage(ledgerPath: ledger),
                  Set(facts.map(\.tool)).isSuperset(of: ["claudeCode", "codexCLI"]) else { continue }
            let reading = CollectorParity.flatten(rows: [], usage: facts)
            if reading == previous { usage = facts; break }
            previous = reading
        }

        let actual = rows.merging(CollectorParity.flatten(rows: [], usage: usage)) { first, _ in first }
        let failures = CollectorParity.failures(actual: actual, side: "mac", expected: expected)
        for failure in failures { XCTFail(failure) }
        if !failures.isEmpty {
            print("collector-parity mac reading:\n\(CollectorParity.render(actual))")
        }
    }

    /// What Codex discovery sees, in counts only, for a run whose Codex rows
    /// never came: this user's processes named `codex` (the sample's and any
    /// real ones), how many run a trusted Codex program, and whether the
    /// scanner's own lookups answer or call the pass unread.
    private static func discoveryReport(_ fixture: CollectorParityHome) async -> String {
        let table = KernelProcessTable.snapshot()
        let uid = UInt32(getuid())
        let named = (table ?? []).filter { $0.name == "codex" && $0.effectiveUID == uid }
        let trusted = named.filter { entry in
            var buffer = [CChar](repeating: 0, count: 4 * 1024)
            guard proc_pidpath(Int32(entry.pid), &buffer, UInt32(buffer.count)) > 0 else { return false }
            return CodexProcessIdentityRules.isTrustedExecutablePath(
                String(cString: buffer), homeDirectory: fixture.home.path, codexHome: fixture.codexRoot.path)
        }
        let service = CodexProviderScanService()
        let lookup: String
        switch await service.findCodexPid(processTable: table) {
        case .observation(let pid): lookup = pid == nil ? "no process" : "a process"
        case .unavailable: lookup = "unread"
        }
        let roots = CodexSessionRoots(registry: SourceRegistry.current)
        let selection = await service.rolloutSelection(
            roots: roots, listed: SessionScanner.codexListedSessionRoots(roots), previousSessionIds: [],
            processTable: table)
        let rollouts = selection.map { "\($0.openPaths.count) open, \($0.visiblePaths.count) visible" } ?? "unread"
        return "Process table: \(table == nil ? "unread" : "read"); codex processes: \(named.count), "
            + "trusted: \(trusted.count); pid lookup: \(lookup); rollouts: \(rollouts)."
    }

    @MainActor
    private static func rows(_ scanner: SessionScanner) -> [ParityRow] {
        (scanner.sessions + scanner.codexSessions).map { session in
            ParityRow(tool: session.provider.rawValue, id: session.id, name: session.displayName,
                      status: session.liveSnapshot.status, model: session.resolvedModel,
                      totalTokens: session.totalTokensConsumed, weeklyTokens: session.weeklyTokensConsumed,
                      children: session.subagents.map { child in
                          ParityChild(id: child.id, name: child.displayName,
                                      kind: child.subagentType.isEmpty ? "child" : child.subagentType,
                                      status: ExternalStateRules.childStatus(isActive: child.isActive,
                                                                             didComplete: child.didComplete,
                                                                             subagentType: child.subagentType),
                                      model: child.model, tokens: child.readTokenCount)
                      })
        }
    }

    /// Day facts per tool, session and model, with their project (the same
    /// query as the Linux half).
    private static func usage(ledgerPath: String) throws -> [ParityUsage] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(ledgerPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw NSError(domain: "CollectorParityMacTests", code: 1)
        }
        defer { sqlite3_close(db) }
        let sql = """
        SELECT harness, COALESCE(child_session_id, parent_session_id), model, project_id, SUM(total_tokens)
        FROM usage_fact WHERE period_grain = 'day'
        GROUP BY harness, COALESCE(child_session_id, parent_session_id), model, project_id
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw NSError(domain: "CollectorParityMacTests", code: 2)
        }
        defer { sqlite3_finalize(statement) }
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
        var result: [ParityUsage] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(ParityUsage(tool: text(0) ?? "", session: text(1), model: text(2) ?? "",
                                      project: text(3), tokens: Int(sqlite3_column_int64(statement, 4))))
        }
        return result
    }
}
#endif
