import Foundation

// MARK: - #171: the Mac and the Linux collector, one set of sample data
//
// Compiled into both test targets from this one file: `PeerSessionViewTests`
// on macOS (the app's own `SessionScanner` reads the sample home) and
// `CollectorLinuxTests` on Linux (`ClaudeCodeCollector`, `CodexCollector`
// and the collector's usage ledger read it). The two paths cannot run on one
// operating system (the app links AppKit; the collector is only in the Linux
// package graph), so both check what they read against one expected-answers
// file, `Tests/Fixtures/collector-parity/expected.json`. A value either side
// reads differently fails that side's build, unless the file lists it as a
// known difference with the issue that tracks it.
//
// Foundation only, no Core: each side turns its own rows into `ParityRow`s.
// Every value here is synthetic.
//
// What it compares: the root session list, each root's name, status, model,
// total and weekly tokens, each child's name, kind, status, model and tokens,
// and daily usage-ledger tokens per tool, session and model with the project
// they count under.
//
// What it does NOT compare (so nobody assumes more): a row's project or
// folder, context used and limit, costs, start and last-activity times,
// operational state, background shell and monitor counts (#64), backend
// provider and route, a child's weekly tokens, grandchildren, usage by week,
// month or project, cost, active time, limits, an unreadable tool versus an
// empty scan (#65), process discovery on Linux (the Linux side uses a fixed
// process table and a dummy Codex executable; the Mac uses real processes),
// Hermes, OpenCode and Antigravity, the collector's HTTP output and the Mac's
// peer view of it, `/home` paths (#168), and Codex spawned agents' own usage.

/// One sample tool home: a Git repository in a plain checkout, a worktree of
/// it, and a folder in the system's temporary folder, with Claude Code and
/// Codex sessions in them.
public final class CollectorParityHome {
    // Session ids (all synthetic).
    public static let claudeWorktree = "c1a0de00-0171-4000-8000-000000000001"
    public static let claudePlain = "c1a0de00-0171-4000-8000-000000000002"
    public static let claudeSameFolder = "c1a0de00-0171-4000-8000-000000000003"
    public static let claudeSubprocess = "c1a0de00-0171-4000-8000-000000000004"
    public static let claudeAgent = "a171scout"
    public static let codexPlain = "c0de0000-0171-4000-8000-000000000001"
    public static let codexWorktree = "c0de0000-0171-4000-8000-000000000002"
    public static let codexAgent = "c0de0000-0171-4000-8000-0000000000a1"

    /// The names the comparison uses instead of ids, so a reader sees which
    /// sample a value belongs to.
    public static let aliases: [String: String] = [
        claudeWorktree: "worktree", claudePlain: "plain", claudeSameFolder: "same-folder",
        claudeSubprocess: "subprocess", claudeAgent: "agent",
        codexPlain: "plain", codexWorktree: "worktree", codexAgent: "agent",
    ]

    public static func alias(_ id: String) -> String { aliases[id] ?? "unexpected:\(id)" }

    // Models: two Claude models in one transcript, a third in its agent; two
    // Codex models across the two rollouts.
    public static let sonnet = "claude-sonnet-4-6"
    public static let opus = "claude-opus-4-7"
    public static let haiku = "claude-haiku-4-5"
    public static let gptPlain = "gpt-5.5"
    public static let gptWorktree = "gpt-5.4"

    public let root: URL
    public let home: URL
    public let now: Date
    public var claudeRoot: URL { home.appendingPathComponent(".claude", isDirectory: true) }
    public var codexRoot: URL { home.appendingPathComponent(".codex", isDirectory: true) }
    public var repository: String { home.appendingPathComponent("work/parity-repo").path }
    public var worktree: String { home.appendingPathComponent("work/parity-repo-feature").path }
    /// A Claude Code subprocess runs in a throwaway folder of the system's
    /// own temporary folder, whose usage counts under `tmp` on either
    /// system. It is made there, not under `home`, so the reading does not
    /// depend on where the test's own temporary folder is (`TMPDIR` on
    /// `/dev/shm`, a short Mac folder): under `home` it read `tmp` only
    /// while `home` itself happened to be in a temporary folder.
    public let scratch: URL
    public var subprocessFolder: String { scratch.appendingPathComponent("tmp00000171").path }
    /// The trusted Codex location the Mac and the collector both accept.
    public var codexExecutable: URL { codexRoot.appendingPathComponent("packages/standalone/current/bin/codex") }

    /// One live Claude Code record, written once its process exists.
    public struct ClaudeRecord {
        public let sessionId: String
        public let cwd: String
        public let startedAt: Date
        public let status: String
        public let updatedAt: Date
    }

    public private(set) var claudeRecords: [ClaudeRecord] = []
    /// Each Codex rollout; each needs a live Codex process holding it open.
    public private(set) var codexRollouts: [URL] = []

    /// - Parameters:
    ///   - parent: a private temporary folder; the home is made inside it.
    ///   - now: the clock the sample times count back from.
    public init(in parent: URL, now: Date? = nil) throws {
        root = parent.appendingPathComponent("collector-parity-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        home = root.appendingPathComponent("home", isDirectory: true)
        scratch = Self.newScratch()
        self.now = now ?? Self.settledNow()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// The sample written straight into `home` (the Mac's isolated child
    /// process, whose own home folder this is).
    public init(home: URL, now: Date? = nil) {
        self.home = home.resolvingSymlinksInPath()
        root = self.home
        scratch = Self.newScratch()
        self.now = now ?? Self.settledNow()
    }

    /// `/tmp/collector-parity-<uuid>` (`/private/tmp` on the Mac), real path.
    private static func newScratch() -> URL {
        URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath()
            .appendingPathComponent("collector-parity-\(UUID().uuidString)", isDirectory: true)
    }

    /// Removes everything the sample wrote, the temporary folder included.
    public func remove() {
        try? FileManager.default.removeItem(at: root)
        removeScratch()
    }

    /// Removes only the folder made in the system's temporary folder.
    public func removeScratch() { try? FileManager.default.removeItem(at: scratch) }

    /// The time zones whose day and week boundaries the two readers use: the
    /// test's own (New York in `check-all.sh`, UTC in the Linux job), UTC,
    /// and New York (the ledger's accounting day).
    private static var boundaryZones: [TimeZone] {
        [TimeZone.current, TimeZone(identifier: "UTC")!, TimeZone(identifier: "America/New_York")!]
    }

    /// The latest day start (any boundary zone) at or before `date`, and the
    /// next week start (Monday 00:00, any boundary zone) after it.
    static func boundaries(around date: Date) -> (lastDayStart: Date, nextWeekStart: Date) {
        var lastDay = Date.distantPast
        var nextWeek = Date.distantFuture
        for zone in boundaryZones {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            calendar.firstWeekday = 2
            lastDay = max(lastDay, calendar.startOfDay(for: date))
            if let week = calendar.dateInterval(of: .weekOfYear, for: date) {
                nextWeek = min(nextWeek, week.end)
            }
        }
        return (lastDay, nextWeek)
    }

    /// Seconds a run needs clear of a boundary: sample times are squeezed
    /// after a day start (see `ago`), and a week start during the run (the
    /// Mac reads up to a few minutes after building) would reset the weekly
    /// totals between building and reading.
    static let dayMargin: TimeInterval = 30
    static let weekMargin: TimeInterval = 5 * 60

    /// Now, once it is far enough from a boundary: within `dayMargin` after a
    /// day start every sample time would collapse onto `now` (equal stamps
    /// change which session reads working), and within `weekMargin` before a
    /// week start the week would end mid-run. Either case waits it out (at
    /// most about five minutes, a few times a week) instead of scaling.
    public static func settledNow() -> Date {
        while true {
            let now = Date()
            let (lastDay, nextWeek) = boundaries(around: now)
            let sinceDay = now.timeIntervalSince(lastDay)
            let untilWeek = nextWeek.timeIntervalSince(now)
            if sinceDay < dayMargin {
                Thread.sleep(forTimeInterval: dayMargin - sinceDay + 0.5)
            } else if untilWeek < weekMargin {
                Thread.sleep(forTimeInterval: untilWeek + dayMargin + 0.5)
            } else {
                return now
            }
        }
    }

    /// A time `seconds` before `now`, squeezed so every sample time stays in
    /// the current week however close to Monday midnight the test runs (in
    /// any time zone the two jobs use).
    public func ago(_ seconds: TimeInterval) -> Date {
        let room = now.timeIntervalSince(Self.boundaries(around: now).lastDayStart) - 2
        let scale = min(1, max(0, room) / 1_000)
        return now.addingTimeInterval(-seconds * scale)
    }

    // MARK: Build

    /// Writes everything but the live Claude records (they name pids).
    public func build() throws {
        try makeRepositories()
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(atPath: subprocessFolder, withIntermediateDirectories: false)
        try writeClaudeTranscripts()
        try writeCodexRollouts()
    }

    private func git(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                             "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + arguments
        var environment = ["HOME": home.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                           "LC_ALL": "C"]
        environment["PATH"] = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "CollectorParityHome", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "git \(arguments.first ?? "") failed"])
        }
    }

    private func makeRepositories() throws {
        try FileManager.default.createDirectory(atPath: repository, withIntermediateDirectories: true)
        try git(["init", "-q", repository])
        try git(["-C", repository, "commit", "-q", "--allow-empty", "-m", "fixture"])
        try git(["-C", repository, "worktree", "add", "-q", "-b", "feature", worktree])
        // #200: the worktree existed before its sessions, as a real one does:
        // visualizer files a session under the repository only then.
        let dotGit = URL(fileURLWithPath: worktree).appendingPathComponent(".git")
        let marker = try String(contentsOf: dotGit, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard marker.hasPrefix("gitdir: /") else {
            throw NSError(domain: "CollectorParityHome", code: 1, userInfo: [NSLocalizedDescriptionKey: "worktree has no gitdir"])
        }
        let admin = String(marker.dropFirst("gitdir: ".count))
        for file in [dotGit.path, admin + "/commondir", admin + "/gitdir"] {
            try FileManager.default.setAttributes([.modificationDate: ago(1_000)], ofItemAtPath: file)
        }
    }

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    private static func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// Claude Code's folder name for a working directory: every character
    /// that is not an ASCII letter or digit becomes `-` (Core's
    /// `PathFormatting.claudeProjectDirName`; the sample paths stay short).
    public static func claudeProjectDirName(_ cwd: String) -> String {
        String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    public func claudeTranscript(cwd: String, sessionId: String) -> URL {
        claudeRoot.appendingPathComponent("projects")
            .appendingPathComponent(Self.claudeProjectDirName(cwd))
            .appendingPathComponent("\(sessionId).jsonl")
    }

    private func write(_ lines: [String], to url: URL, modified: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private func user(_ text: String, at date: Date, session: String, cwd: String) throws -> String {
        try Self.line(["type": "user", "timestamp": Self.iso(date), "sessionId": session, "cwd": cwd,
                       "message": ["role": "user", "content": text]])
    }

    private func assistant(_ id: String, model: String, at date: Date, session: String, cwd: String,
                           input: Int, cacheWrite: Int, cacheRead: Int, output: Int,
                           content: [[String: Any]] = [["type": "text", "text": "ok"]]) throws -> String {
        let usage: [String: Any] = ["input_tokens": input, "cache_creation_input_tokens": cacheWrite,
                                    "cache_read_input_tokens": cacheRead, "output_tokens": output]
        return try Self.line(["type": "assistant", "timestamp": Self.iso(date), "sessionId": session, "cwd": cwd,
                              "message": ["id": id, "model": model, "role": "assistant", "type": "message",
                                          "usage": usage, "content": content]])
    }

    private func writeClaudeTranscripts() throws {
        // The worktree session: one finished turn in Sonnet, then a turn in
        // Opus that is still running a tool, after an agent (Haiku) it
        // started in the foreground has finished.
        let w = Self.claudeWorktree
        try write([
            try user("start", at: ago(900), session: w, cwd: worktree),
            try assistant("msg_w1", model: Self.sonnet, at: ago(890), session: w, cwd: worktree,
                          input: 1_000, cacheWrite: 200, cacheRead: 300, output: 100),
            try user("next", at: ago(120), session: w, cwd: worktree),
            try assistant("msg_w2", model: Self.opus, at: ago(110), session: w, cwd: worktree,
                          input: 2_000, cacheWrite: 0, cacheRead: 500, output: 250,
                          content: [["type": "tool_use", "id": "toolu_w_agent", "name": "Agent",
                                     "input": ["description": "Scout the parser", "subagent_type": "Explore",
                                               "prompt": "look"]]]),
            // A foreground agent's result, as Claude Code writes it (the shape
            // of the parser's own regression samples): the text names the
            // agent (`agentId: <id>`), which links it to the call above and
            // marks it finished.
            try Self.line(["type": "user", "timestamp": Self.iso(ago(60)), "sessionId": w, "cwd": worktree,
                           "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_w_agent",
                                                                    "content": [["type": "text", "text":
                                                                        "found it\nagentId: \(Self.claudeAgent) (use SendMessage to continue this agent)"]]]]],
                           "toolUseResult": ["agentId": Self.claudeAgent, "status": "completed"]]),
            try assistant("msg_w3", model: Self.opus, at: ago(50), session: w, cwd: worktree,
                          input: 2_600, cacheWrite: 0, cacheRead: 700, output: 40,
                          content: [["type": "tool_use", "id": "toolu_w_bash", "name": "Bash",
                                     "input": ["command": "true"]]]),
        ], to: claudeTranscript(cwd: worktree, sessionId: w), modified: ago(50))
        let agentDir = claudeTranscript(cwd: worktree, sessionId: w).deletingPathExtension()
            .appendingPathComponent("subagents")
        try write([
            try Self.line(["type": "user", "timestamp": Self.iso(ago(105)), "isSidechain": true,
                           "agentId": Self.claudeAgent, "sessionId": w, "cwd": worktree,
                           "message": ["role": "user", "content": "look"]]),
            try Self.line(["type": "assistant", "timestamp": Self.iso(ago(70)), "isSidechain": true,
                           "agentId": Self.claudeAgent, "sessionId": w, "cwd": worktree,
                           "message": ["id": "msg_a1", "model": Self.haiku, "role": "assistant", "type": "message",
                                       "usage": ["input_tokens": 400, "cache_creation_input_tokens": 0,
                                                 "cache_read_input_tokens": 0, "output_tokens": 60],
                                       "content": [["type": "text", "text": "found it"]]]]),
        ], to: agentDir.appendingPathComponent("agent-\(Self.claudeAgent).jsonl"), modified: ago(70))

        // The plain checkout: a finished conversation across two models.
        let p = Self.claudePlain
        try write([
            try user("hello", at: ago(800), session: p, cwd: repository),
            try assistant("msg_p1", model: Self.sonnet, at: ago(790), session: p, cwd: repository,
                          input: 3_000, cacheWrite: 1_000, cacheRead: 0, output: 300),
            try user("again", at: ago(700), session: p, cwd: repository),
            try assistant("msg_p2", model: Self.opus, at: ago(690), session: p, cwd: repository,
                          input: 500, cacheWrite: 0, cacheRead: 4_000, output: 120),
        ], to: claudeTranscript(cwd: repository, sessionId: p), modified: ago(690))

        // A second session in the same folder, started later: a same-folder group.
        let s = Self.claudeSameFolder
        try write([
            try user("side", at: ago(400), session: s, cwd: repository),
            try assistant("msg_s1", model: Self.sonnet, at: ago(390), session: s, cwd: repository,
                          input: 700, cacheWrite: 0, cacheRead: 0, output: 70),
        ], to: claudeTranscript(cwd: repository, sessionId: s), modified: ago(390))

        // A Claude Code run the plain session started as a subprocess, in a
        // temporary folder; its transcript names its parent.
        let c = Self.claudeSubprocess
        try write([
            try Self.line(["type": "derived-from", "v": 1, "sessionId": c,
                           "sessions": [["type": "claude_code_session", "id": p, "via": "subprocess"]]]),
            try user("probe", at: ago(300), session: c, cwd: subprocessFolder),
            try assistant("msg_c1", model: Self.sonnet, at: ago(290), session: c, cwd: subprocessFolder,
                          input: 900, cacheWrite: 100, cacheRead: 0, output: 30),
        ], to: claudeTranscript(cwd: subprocessFolder, sessionId: c), modified: ago(290))

        claudeRecords = [
            ClaudeRecord(sessionId: w, cwd: worktree, startedAt: ago(905), status: "busy", updatedAt: ago(5)),
            ClaudeRecord(sessionId: p, cwd: repository, startedAt: ago(805), status: "idle", updatedAt: ago(600)),
            ClaudeRecord(sessionId: s, cwd: repository, startedAt: ago(405), status: "idle", updatedAt: ago(380)),
            ClaudeRecord(sessionId: c, cwd: subprocessFolder, startedAt: ago(305), status: "idle", updatedAt: ago(280)),
        ]
    }

    /// `sessions/<pid>.json` for each record, once its process is running.
    public func writeClaudeRecords(pids: [String: Int32]) throws {
        let folder = claudeRoot.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for record in claudeRecords {
            guard let pid = pids[record.sessionId] else { continue }
            let object: [String: Any] = [
                "pid": Int(pid), "sessionId": record.sessionId, "cwd": record.cwd, "entrypoint": "cli",
                "startedAt": (record.startedAt.timeIntervalSince1970 * 1000).rounded(),
                "status": record.status, "updatedAt": (record.updatedAt.timeIntervalSince1970 * 1000).rounded(),
            ]
            let url = folder.appendingPathComponent("\(pid).json")
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
        }
    }

    private func codexRollout(_ id: String, at date: Date) -> URL {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let folder = String(format: "%04d/%02d/%02d", parts.year!, parts.month!, parts.day!)
        let stamp = String(format: "%04d-%02d-%02dT%02d-%02d-%02d", parts.year!, parts.month!, parts.day!,
                           parts.hour!, parts.minute!, parts.second!)
        return codexRoot.appendingPathComponent("sessions/\(folder)/rollout-\(stamp)-\(id).jsonl")
    }

    private func tokenCount(at date: Date, input: Int, cached: Int, output: Int, lastInput: Int) throws -> String {
        try Self.line(["timestamp": Self.iso(date), "type": "event_msg", "payload": [
            "type": "token_count", "info": [
                "model_context_window": 258_400,
                "total_token_usage": ["input_tokens": input, "cached_input_tokens": cached,
                                      "output_tokens": output, "total_tokens": input + output],
                "last_token_usage": ["input_tokens": lastInput, "cached_input_tokens": 0, "output_tokens": 10],
            ]]])
    }

    private func writeCodexRollouts() throws {
        // The plain checkout: a finished turn that spawned an agent.
        let start = ago(850)
        let plain = codexRollout(Self.codexPlain, at: start)
        try write([
            try Self.line(["timestamp": Self.iso(start), "type": "session_meta", "payload": [
                "id": Self.codexPlain, "cwd": repository, "timestamp": Self.iso(start), "model": Self.gptPlain]]),
            try Self.line(["timestamp": Self.iso(ago(849)), "type": "turn_context", "payload": ["model": Self.gptPlain]]),
            try Self.line(["timestamp": Self.iso(ago(848)), "type": "event_msg", "payload": [
                "type": "task_started", "turn_id": "turn-1", "model_context_window": 258_400]]),
            try tokenCount(at: ago(840), input: 5_000, cached: 2_000, output: 600, lastInput: 3_000),
            try Self.line(["timestamp": Self.iso(ago(835)), "type": "event_msg", "payload": [
                "type": "collab_agent_spawn_end", "new_thread_id": Self.codexAgent, "new_agent_nickname": "Scout",
                "new_agent_role": "explorer", "prompt": "look", "model": Self.gptPlain]]),
            try tokenCount(at: ago(830), input: 8_000, cached: 3_000, output: 900, lastInput: 3_000),
            try Self.line(["timestamp": Self.iso(ago(829)), "type": "event_msg", "payload": [
                "type": "task_complete", "turn_id": "turn-1", "duration_ms": 19_000]]),
        ], to: plain, modified: ago(829))

        // The worktree: a second model, still mid-turn.
        let wStart = ago(200)
        let worktreeRollout = codexRollout(Self.codexWorktree, at: wStart)
        try write([
            try Self.line(["timestamp": Self.iso(wStart), "type": "session_meta", "payload": [
                "id": Self.codexWorktree, "cwd": worktree, "timestamp": Self.iso(wStart), "model": Self.gptWorktree]]),
            try Self.line(["timestamp": Self.iso(ago(199)), "type": "turn_context", "payload": ["model": Self.gptWorktree]]),
            try Self.line(["timestamp": Self.iso(ago(198)), "type": "event_msg", "payload": [
                "type": "task_started", "turn_id": "turn-1", "model_context_window": 258_400]]),
            try tokenCount(at: ago(20), input: 12_000, cached: 4_000, output: 1_500, lastInput: 6_000),
        ], to: worktreeRollout, modified: ago(20))
        codexRollouts = [plain, worktreeRollout]
    }

    /// Puts a Codex executable at the trusted path: the Mac copies a real
    /// program there (it must run, holding a rollout open); the collector
    /// only needs an executable file.
    public func installCodexExecutable(copying source: URL? = nil) throws {
        try FileManager.default.createDirectory(at: codexExecutable.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if let source {
            try FileManager.default.copyItem(at: source, to: codexExecutable)
        } else {
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: codexExecutable)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexExecutable.path)
    }
}

// MARK: - What a person sees, on either side

/// One root row as a person sees it, from either reader.
public struct ParityRow {
    public var tool: String
    public var id: String
    public var name: String?
    public var status: String?
    public var model: String?
    public var totalTokens: Int?
    public var weeklyTokens: Int?
    public var children: [ParityChild]

    public init(tool: String, id: String, name: String?, status: String?, model: String?,
                totalTokens: Int?, weeklyTokens: Int?, children: [ParityChild]) {
        self.tool = tool
        self.id = id
        self.name = name
        self.status = status
        self.model = model
        self.totalTokens = totalTokens
        self.weeklyTokens = weeklyTokens
        self.children = children
    }
}

/// One agent or grouped session listed under a root.
public struct ParityChild {
    public var id: String
    public var name: String?
    public var kind: String?
    public var status: String?
    public var model: String?
    public var tokens: Int?

    public init(id: String, name: String?, kind: String?, status: String?, model: String?, tokens: Int?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.status = status
        self.model = model
        self.tokens = tokens
    }
}

/// Usage-ledger tokens for one tool, session and model, and the project the
/// usage is counted under.
public struct ParityUsage {
    public var tool: String
    public var session: String?
    public var model: String
    public var project: String?
    public var tokens: Int

    public init(tool: String, session: String?, model: String, project: String?, tokens: Int) {
        self.tool = tool
        self.session = session
        self.model = model
        self.project = project
        self.tokens = tokens
    }
}

public enum CollectorParity {
    /// `Tests/Fixtures/collector-parity/expected.json`.
    public static var expectedFile: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/collector-parity/expected.json")
    }

    /// One value the Linux collector reads that is not the expected answer,
    /// accepted while the issue that tracks it is open. Fixing it means
    /// deleting its line: an entry whose difference no longer happens fails
    /// the build too. Only Linux has known differences: the Mac's reading is
    /// what `expected` records.
    public struct KnownDifference: Decodable {
        public let side: String
        public let key: String
        public let actual: String
        public let issue: Int
    }

    /// An expected value (the Mac's reading) believed wrong, with the issue
    /// that tracks it. It stays the expected answer until that issue is
    /// settled; any failure on its key names the issue.
    public struct QuestionedValue: Decodable {
        public let key: String
        public let issue: Int
    }

    public struct Expected: Decodable {
        public let expected: [String: String]
        public let knownDifferences: [KnownDifference]
        public let questionedExpected: [QuestionedValue]

        enum CodingKeys: String, CodingKey { case expected, knownDifferences, questionedExpected }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            expected = try container.decode([String: String].self, forKey: .expected)
            knownDifferences = try container.decode([KnownDifference].self, forKey: .knownDifferences)
            questionedExpected = try container.decodeIfPresent([QuestionedValue].self, forKey: .questionedExpected) ?? []
        }
    }

    /// A problem with `expected.json` itself, in words a reader can act on.
    public struct FileProblem: Error, CustomStringConvertible {
        public let description: String
    }

    /// The sides a known difference may name.
    static let differenceSides: Set<String> = ["linux"]

    public static func load() throws -> Expected {
        try load(Data(contentsOf: expectedFile))
    }

    public static func load(_ data: Data) throws -> Expected {
        // Strict JSON: some Foundation versions accept a trailing comma, which
        // the other system's would then refuse. The file holds no strings
        // with a comma before a bracket, so a plain scan finds them.
        let text = String(decoding: data, as: UTF8.self)
        if let range = text.range(of: #",\s*[\]}]"#, options: .regularExpression) {
            let line = text[..<range.lowerBound].reduce(into: 1) { count, character in
                if character == "\n" { count += 1 }
            }
            throw FileProblem(description: "\(expectedFile.lastPathComponent) is not valid JSON: a trailing comma "
                + "on line \(line) (after the last entry of a list or object).")
        }
        do {
            _ = try JSONSerialization.jsonObject(with: data)
        } catch {
            let detail = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? "\(error)"
            throw FileProblem(description: "\(expectedFile.lastPathComponent) is not valid JSON: \(detail) "
                + "(a trailing comma after the last entry of a list is a common cause).")
        }
        let file: Expected
        do {
            file = try JSONDecoder().decode(Expected.self, from: data)
        } catch {
            throw FileProblem(description: "\(expectedFile.lastPathComponent) does not have the expected shape: \(error)")
        }
        var problems: [String] = []
        var seen = Set<String>()
        for entry in file.knownDifferences {
            if !differenceSides.contains(entry.side) {
                problems.append("known difference \(entry.key) names side \"\(entry.side)\"; the only side is \"linux\" "
                    + "(the Mac's reading is the expected answer).")
            }
            if entry.issue <= 0 { problems.append("known difference \(entry.key) has no issue number.") }
            if !seen.insert("\(entry.side)\u{1F}\(entry.key)\u{1F}\(entry.actual)").inserted {
                problems.append("known difference \(entry.key) = \(entry.actual) is listed twice.")
            }
        }
        for entry in file.questionedExpected {
            if file.expected[entry.key] == nil {
                problems.append("questioned value \(entry.key) is not a key of expected.")
            }
            if entry.issue <= 0 { problems.append("questioned value \(entry.key) has no issue number.") }
        }
        guard problems.isEmpty else {
            throw FileProblem(description: "\(expectedFile.lastPathComponent): " + problems.joined(separator: " "))
        }
        return file
    }

    static let absent = "<absent>"

    private static func clean(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// Every value a person sees, as `key → value`. An unread value has no key.
    public static func flatten(rows: [ParityRow], usage: [ParityUsage]) -> [String: String] {
        var map: [String: String] = [:]
        func put(_ key: String, _ value: String?) { if let value = clean(value) { map[key] = value } }
        for tool in Set(rows.map(\.tool)) {
            map["\(tool).roots"] = rows.filter { $0.tool == tool }.map { CollectorParityHome.alias($0.id) }
                .sorted().joined(separator: ", ")
        }
        for row in rows {
            let base = "\(row.tool).\(CollectorParityHome.alias(row.id))"
            put("\(base).name", row.name)
            put("\(base).status", row.status)
            put("\(base).model", row.model)
            put("\(base).tokens.total", row.totalTokens.map(String.init))
            put("\(base).tokens.week", row.weeklyTokens.map(String.init))
            put("\(base).children", row.children.map { CollectorParityHome.alias($0.id) }.sorted().joined(separator: ", "))
            for child in row.children {
                let key = "\(base).child.\(CollectorParityHome.alias(child.id))"
                put("\(key).name", child.name)
                put("\(key).kind", child.kind)
                put("\(key).status", child.status)
                put("\(key).model", child.model)
                put("\(key).tokens", child.tokens.map(String.init))
            }
        }
        var tokens: [String: Int] = [:]
        var projects: [String: Set<String>] = [:]
        for fact in usage {
            let session = fact.session.map(CollectorParityHome.alias) ?? "none"
            let key = "usage.\(fact.tool).\(session).\(fact.model)"
            tokens[key, default: 0] += fact.tokens
            projects[key, default: []].insert(clean(fact.project) ?? "none")
        }
        for (key, value) in tokens { map["\(key).tokens"] = String(value) }
        for (key, value) in projects { map["\(key).project"] = value.sorted().joined(separator: ", ") }
        return map
    }

    /// The failures for one side (`"mac"` or `"linux"`): every value that
    /// differs from the expected answer and is not a listed known difference,
    /// and every listed known difference of this side that no longer happens.
    public static func failures(actual: [String: String], side: String, expected: Expected) -> [String] {
        var failures: [String] = []
        let known = expected.knownDifferences.filter { $0.side == side }
        var used = Set<String>()
        func identity(_ entry: KnownDifference) -> String { "\(entry.key)\u{1F}\(entry.actual)" }
        for key in Set(actual.keys).union(expected.expected.keys).sorted() {
            let want = expected.expected[key] ?? absent
            let got = actual[key] ?? absent
            guard want != got else { continue }
            if let entry = known.first(where: { $0.key == key && $0.actual == got }) {
                used.insert(identity(entry))
                continue
            }
            var message = "\(side) reads \(key) = \(got), expected \(want)."
            if side == "mac" {
                message += " The expected answers are the Mac's reading: if the Mac's behaviour changed on purpose, "
                    + "update this value under expected in expected.json; the Linux job then shows whether Linux agrees."
            } else {
                message += " A new Mac/Linux difference: list it under knownDifferences in expected.json with the "
                    + "issue that tracks it, or fix the collector."
            }
            if let questioned = expected.questionedExpected.first(where: { $0.key == key }) {
                message += " The expected value itself is questioned in #\(questioned.issue)."
            }
            failures.append(message)
        }
        for entry in known where !used.contains(identity(entry)) {
            failures.append("\(side): known difference \(entry.key) = \(entry.actual) (#\(entry.issue)) no longer happens "
                + "(reads \(actual[entry.key] ?? absent)). Delete its line from expected.json.")
        }
        return failures
    }

    /// The whole reading, one `"key": "value"` per line in key order, the
    /// shape of `expected.json`'s `expected` object.
    public static func render(_ map: [String: String]) -> String {
        map.keys.sorted().map { key in
            let value = map[key]!.replacingOccurrences(of: "\"", with: "\\\"")
            return "    \"\(key)\": \"\(value)\","
        }.joined(separator: "\n")
    }
}
