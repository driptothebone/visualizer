import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest
#if canImport(Crypto)
import Crypto
#endif

/// Fixture homes for the Claude Code and Codex collectors (P3), built in a
/// private temporary folder from the sanitised transcripts in
/// `Tests/Fixtures/linux-collector/tool-homes`. Nothing here reads a real
/// home folder, a live tool file or the live collector.
struct ToolHome {
    /// The fixture's "now": the golden rows are computed against it.
    static let now = date("2026-09-22T10:30:00Z")
    /// Every fixture file's modification time, unless a test says otherwise.
    static let writtenAt = date("2026-09-22T10:00:20Z")
    static let utc = TimeZone(identifier: "UTC")!

    let root: URL
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    var claudeRoot: URL { home.appendingPathComponent(".claude", isDirectory: true) }
    var codexRoot: URL { home.appendingPathComponent(".codex", isDirectory: true) }
    var work: URL { root.appendingPathComponent("work", isDirectory: true) }

    static var sources: URL { LinuxFixtures.root.appendingPathComponent("tool-homes", isDirectory: true) }

    init(file: StaticString = #filePath, line: UInt = #line) throws {
        root = try LinuxFixtures.temporaryFolder(file: file, line: line)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    static func milliseconds(_ text: String) -> Double { date(text).timeIntervalSince1970 * 1000 }

    // MARK: Building

    @discardableResult
    func makeWorkFolder(_ name: String) throws -> String {
        let url = work.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// Copies a committed fixture transcript to `destination`.
    func copy(_ fixture: String, to destination: URL, modified: Date = ToolHome.writtenAt) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.sources.appendingPathComponent(fixture), to: destination)
        try setModified(destination, modified)
    }

    func write(_ text: String, to destination: URL, modified: Date = ToolHome.writtenAt) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: destination)
        try setModified(destination, modified)
    }

    func setModified(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// `sessions/<pid>.json` as Claude Code writes it.
    func writeClaudeSession(pid: Int32, sessionId: String, cwd: String, startedAt: String,
                            entrypoint: String = "cli", status: String? = "idle", updatedAt: String? = nil) throws {
        var object: [String: Any] = ["pid": Int(pid), "sessionId": sessionId, "cwd": cwd,
                                     "startedAt": Self.milliseconds(startedAt), "entrypoint": entrypoint]
        if let status { object["status"] = status }
        if let updatedAt { object["updatedAt"] = Self.milliseconds(updatedAt) }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try write(String(decoding: data, as: UTF8.self),
                  to: claudeRoot.appendingPathComponent("sessions/\(pid).json"))
    }

    func claudeTranscript(cwd: String, sessionId: String) -> URL {
        claudeRoot.appendingPathComponent("projects")
            .appendingPathComponent(PathFormatting.claudeProjectDirName(from: cwd))
            .appendingPathComponent("\(sessionId).jsonl")
    }

    /// The same transcript path, and a collector over this home, under names
    /// the release privacy scan reads as plain words (#148 tests).
    func transcriptFile(cwd: String, sessionId: String) -> URL {
        claudeTranscript(cwd: cwd, sessionId: sessionId)
    }

    func collectorForClaude(conversations: @escaping ([String: [String]]) -> [String: String] = { _ in [:] }) -> ClaudeCodeCollector {
        ClaudeCodeCollector(claudeRoot: claudeRoot, timeZone: Self.utc, conversations: conversations)
    }

    func codexRollout(_ name: String, day: String = "2026/09/22") -> URL {
        codexRoot.appendingPathComponent("sessions/\(day)/\(name)")
    }

    /// A stand-in `~/.local/bin/codex` (an executable file; never run), so
    /// `CodexProcessIdentityRules` trusts a fake process that names it.
    func installFakeCodexExecutable() throws -> String {
        let url = home.appendingPathComponent(".local/bin/codex")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    /// Where a stock `npm i -g @openai/codex` puts the native binary. A
    /// stand-in executable file (never run); `relativePath` is under
    /// `~/.npm-global/lib/node_modules`.
    @discardableResult
    func installFakeNpmCodexExecutable(_ relativePath: String, permissions: Int = 0o755) throws -> String {
        let url = home.appendingPathComponent(".npm-global/lib/node_modules").appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        return url.path
    }

    /// What the current launcher (`codex-cli/bin/codex.js`) spawns:
    /// `<vendor>/<triple>/bin/codex`, `<vendor>` the platform package's (nested
    /// or hoisted) or the main package's own.
    static let npmPlatformPackageNested =
        "@openai/codex/node_modules/@openai/codex-linux-arm64/vendor/aarch64-unknown-linux-musl/bin/codex"
    static let npmPlatformPackageHoisted = "@openai/codex-linux-arm64/vendor/aarch64-unknown-linux-musl/bin/codex"
    static let npmNativeVendor = "@openai/codex/vendor/aarch64-unknown-linux-musl/bin/codex"
    /// Older releases: `<vendor>/<triple>/codex/codex` in the same places.
    static let npmLegacyLayouts = [
        "@openai/codex/node_modules/@openai/codex-linux-arm64/vendor/aarch64-unknown-linux-musl/codex/codex",
        "@openai/codex-linux-arm64/vendor/aarch64-unknown-linux-musl/codex/codex",
        "@openai/codex/vendor/aarch64-unknown-linux-musl/codex/codex",
    ]

    // MARK: The standard fixture homes

    static let alphaSession = "a1b2c3d4-0000-4000-8000-00000000000a"
    static let betaSession = "a1b2c3d4-0000-4000-8000-00000000000b"
    static let headlessSession = "a1b2c3d4-0000-4000-8000-00000000000c"
    static let deadSession = "a1b2c3d4-0000-4000-8000-00000000000d"
    static let reusedSession = "a1b2c3d4-0000-4000-8000-00000000000e"
    static let sdkSession = "a1b2c3d4-0000-4000-8000-00000000000f"

    /// Claude Code: two live projects (one with an agent and a same-cwd
    /// headless child), a session whose process is gone, one whose pid now
    /// belongs to a newer process, and a malformed session file.
    func buildClaudeHome() throws -> FixedProcessTable {
        let alpha = try makeWorkFolder("alpha-project")
        let beta = try makeWorkFolder("beta-project")
        try writeClaudeSession(pid: 4242, sessionId: Self.alphaSession, cwd: alpha,
                               startedAt: "2026-09-22T09:59:00Z", updatedAt: "2026-09-22T10:00:14Z")
        try writeClaudeSession(pid: 4343, sessionId: Self.betaSession, cwd: beta,
                               startedAt: "2026-09-22T10:00:30Z", status: nil)
        try writeClaudeSession(pid: 4444, sessionId: Self.headlessSession, cwd: alpha,
                               startedAt: "2026-09-22T10:05:00Z", status: "busy",
                               updatedAt: "2026-09-22T10:05:01Z")
        // An SDK one-shot (temp folder, `sdk-cli`) started by alpha's process
        // through a helper; it has written no transcript yet.
        try writeClaudeSession(pid: 4848, sessionId: Self.sdkSession, cwd: "/" + "tmp/claude-sdk-fixture-\(Self.sdkSession)",
                               startedAt: "2026-09-22T10:20:00Z", entrypoint: "sdk-cli", status: nil)
        try writeClaudeSession(pid: 4646, sessionId: Self.deadSession, cwd: alpha, startedAt: "2026-09-22T08:00:00Z")
        try writeClaudeSession(pid: 4545, sessionId: Self.reusedSession, cwd: beta, startedAt: "2026-09-22T07:00:00Z")
        try write("not json", to: claudeRoot.appendingPathComponent("sessions/4747.json"))

        try copy("claude/alpha-main.jsonl", to: claudeTranscript(cwd: alpha, sessionId: Self.alphaSession))
        try copy("claude/alpha-agent.jsonl", to: claudeTranscript(cwd: alpha, sessionId: Self.alphaSession)
            .deletingPathExtension().appendingPathComponent("subagents/agent-scout01.jsonl"))
        try copy("claude/alpha-headless.jsonl", to: claudeTranscript(cwd: alpha, sessionId: Self.headlessSession),
                 modified: Self.date("2026-09-22T10:06:00Z"))
        try copy("claude/beta-unknown-model.jsonl", to: claudeTranscript(cwd: beta, sessionId: Self.betaSession))
        try copy("claude/alpha-headless.jsonl", to: claudeTranscript(cwd: beta, sessionId: Self.reusedSession))

        return FixedProcessTable([
            CollectorProcess(pid: 4242, parentPID: 100, startedAt: Self.date("2026-09-22T09:58:59Z")),
            CollectorProcess(pid: 4343, parentPID: 100, startedAt: Self.date("2026-09-22T10:00:29Z")),
            CollectorProcess(pid: 4444, parentPID: 100, startedAt: Self.date("2026-09-22T10:04:59Z")),
            CollectorProcess(pid: 4848, parentPID: 4900, startedAt: Self.date("2026-09-22T10:19:59Z")),
            CollectorProcess(pid: 4900, parentPID: 4242, startedAt: Self.date("2026-09-22T10:19:58Z")),
            // The pid of a session started at 07:00, now a process from 09:00.
            CollectorProcess(pid: 4545, parentPID: 1, startedAt: Self.date("2026-09-22T09:00:00Z")),
        ])
    }

    static let codexRootId = "00000000-0000-4000-8000-0000000c0001"
    static let codexSiblingId = "00000000-0000-4000-8000-0000000c0002"
    static let codexFinishedId = "00000000-0000-4000-8000-0000000c0003"
    static let codexHelperId = "00000000-0000-4000-8000-0000000c0004"
    static let codexOtherId = "00000000-0000-4000-8000-0000000c0005"

    /// Codex: an open root with a spawned agent and an explicit-lineage
    /// helper; a same-cwd sibling without a model (its own root: the Core
    /// lineage rule applies the same-cwd fallback only to rollouts outside an
    /// explicit lineage); an open session in another project without a
    /// model; a finished one-shot whose quota still counts; and an untrusted
    /// `codex` process that claims it.
    func buildCodexHome() throws -> FixedProcessTable {
        let executable = try installFakeCodexExecutable()
        let root = codexRollout("rollout-2026-09-22T10-00-00-\(Self.codexRootId).jsonl")
        let sibling = codexRollout("rollout-2026-09-22T10-10-00-\(Self.codexSiblingId).jsonl")
        let finished = codexRollout("rollout-2026-09-22T08-00-00-\(Self.codexFinishedId).jsonl")
        let helper = codexRollout("rollout-2026-09-22T10-12-00-\(Self.codexHelperId).jsonl")
        let other = codexRollout("rollout-2026-09-22T10-15-00-\(Self.codexOtherId).jsonl")
        try copy("codex/root.jsonl", to: root, modified: Self.date("2026-09-22T10:25:30Z"))
        try copy("codex/same-cwd-no-model.jsonl", to: sibling, modified: Self.date("2026-09-22T10:20:00Z"))
        try copy("codex/finished-one-shot.jsonl", to: finished, modified: Self.date("2026-09-22T08:05:00Z"))
        try copy("codex/helper-child.jsonl", to: helper, modified: Self.date("2026-09-22T10:22:00Z"))
        try copy("codex/other-unknown-model.jsonl", to: other, modified: Self.date("2026-09-22T10:24:00Z"))
        return FixedProcessTable([
            CollectorProcess(pid: 5001, executablePath: executable),
            CollectorProcess(pid: 5002, executablePath: executable),
            CollectorProcess(pid: 5005, executablePath: executable),
            CollectorProcess(pid: 6000, executablePath: work.appendingPathComponent("bin/codex").path),
        ], openFiles: [
            5001: [root.path, helper.path, "/dev/null"],
            5002: [sibling.path],
            5005: [other.path],
            6000: [finished.path],
        ])
    }
}

/// Every entry under a folder with what a write, replace or touch changes:
/// inode, size, modification time and a content digest. Equal before and
/// after proves the collector changed none of the tool's files.
struct FileTreeSnapshot: Equatable {
    struct Entry: Equatable {
        let inode: UInt64
        let size: Int64
        let modifiedNanoseconds: Int64
        let digest: String?
    }

    let entries: [String: Entry]

    init(_ root: URL) throws {
        var entries: [String: Entry] = [:]
        let base = root.path
        func visit(_ path: String) throws {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
            let digest: String? = isDirectory ? nil : (try? Data(contentsOf: URL(fileURLWithPath: path)))
                .map { LinuxFixtures.hex(SHA256.hash(data: $0)) }
            entries[String(path.dropFirst(base.count))] = Entry(
                inode: UInt64(info.st_ino), size: Int64(info.st_size),
                modifiedNanoseconds: Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec),
                digest: digest)
            if isDirectory {
                for name in try FileManager.default.contentsOfDirectory(atPath: path).sorted() {
                    try visit(path + "/" + name)
                }
            }
        }
        try visit(base)
        self.entries = entries
    }
}

enum GoldenRows {
    static var folder: URL { LinuxFixtures.root.appendingPathComponent("golden", isDirectory: true) }

    /// The bytes a reading is compared by: sorted keys, ISO-8601 dates.
    static func encode(_ reading: CollectorReading) throws -> Data {
        struct Document: Encodable {
            let sessions: [CollectorSession]
            let rateLimits: CollectorRateLimits?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Document(sessions: reading.sessions, rateLimits: reading.rateLimits))
    }

    /// Compares a reading with `golden/<name>.json`. On a mismatch the
    /// actual document is in the failure; with `COLLECTOR_GOLDEN_OUT` set to
    /// a folder it is also written there for review (never into the repo).
    static func assertMatches(_ reading: CollectorReading, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try encode(reading)
        if let out = ProcessInfo.processInfo.environment["COLLECTOR_GOLDEN_OUT"], out.hasPrefix("/") {
            try actual.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).json"))
        }
        guard let expected = FileManager.default.contents(atPath: folder.appendingPathComponent("\(name).json").path) else {
            XCTFail("golden/\(name).json is missing. Actual:\n\(String(decoding: actual, as: UTF8.self))", file: file, line: line)
            return
        }
        let lhs = try JSONSerialization.jsonObject(with: actual) as? NSDictionary
        let rhs = try JSONSerialization.jsonObject(with: expected) as? NSDictionary
        XCTAssertEqual(lhs, rhs, "golden/\(name).json differs. Actual:\n\(String(decoding: actual, as: UTF8.self))",
                       file: file, line: line)
    }
}
