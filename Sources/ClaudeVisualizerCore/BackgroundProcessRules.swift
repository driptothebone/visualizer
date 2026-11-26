import Foundation

/// What the transcript knows about one open background task (a Claude
/// `run_in_background` shell or a `Monitor`), captured from its tool_use.
///
/// The label is derived from the command's PROGRAM ("swift build", "make
/// audit") rather than exported verbatim: `state.json` is served to the other
/// Mac and the web dashboard, and a raw command line can carry a token or a
/// password in an argument. The description is the model's own prose summary
/// of the command, which the transcript already shows the owner.
public struct BackgroundTaskDetail: Equatable, Sendable {
    public let kind: String
    public let label: String
    public let description: String?
    public let startedAt: Date?

    public init(kind: String, label: String, description: String?, startedAt: Date?) {
        self.kind = kind
        self.label = label
        self.description = description
        self.startedAt = startedAt
    }
}

/// Whether the process behind a background task was seen by the meter.
public enum BackgroundProcessState: String, Equatable, Sendable {
    /// The task's process tree is running right now.
    case running
    /// The meter saw the process earlier and it has since exited; the
    /// completion notification usually lands a moment later.
    case exited
    /// The meter has never found a process for this task (it may run under a
    /// launcher shape the meter does not recognize). Subject to bounded
    /// export expiry when there is no process evidence.
    case unobserved
}

/// One open background task, with process metering when available.
public struct BackgroundTaskInfo: Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let label: String
    public let description: String?
    public let startedAt: Date?
    public var processState: BackgroundProcessState
    public var pid: Int?
    /// Percent of ONE core over the last metering interval (can exceed 100).
    public var cpuPercent: Double?
    /// Summed physical footprint of the task's process tree.
    public var memoryBytes: UInt64?

    public init(
        id: String,
        kind: String,
        label: String,
        description: String?,
        startedAt: Date?,
        processState: BackgroundProcessState = .unobserved,
        pid: Int? = nil,
        cpuPercent: Double? = nil,
        memoryBytes: UInt64? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.description = description
        self.startedAt = startedAt
        self.processState = processState
        self.pid = pid
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }
}

public enum BackgroundProcessRules {
    /// Longest description exported per task.
    public static let maxDescriptionLength = 120
    /// Longest program label exported per task.
    public static let maxLabelLength = 32

    /// An unobserved process gives no liveness evidence. Monitors normally have
    /// bounded tool timeouts (the observed launches use 30 minutes); two hours
    /// allows for delays without keeping a lost monitor indefinitely. A shell
    /// has no such cap while its owner is working. Never expire a seen process.
    public static func shouldKeep(_ task: BackgroundTaskInfo, sessionWorking: Bool, now: Date) -> Bool {
        guard task.processState == .unobserved, let startedAt = task.startedAt else { return true }
        let age = now.timeIntervalSince(startedAt)
        guard age.isFinite, age >= 0 else { return true }
        if task.kind == "monitor", age > 2 * 60 * 60 { return false }
        return sessionWorking || age <= 10 * 60
    }

    /// Builds the transcript-side detail for a background launch.
    public static func detail(kind: String, input: [String: Any]?, startedAt: Date?) -> BackgroundTaskDetail {
        let command = input?["command"] as? String
        let rawDescription = (input?["description"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let description = rawDescription.flatMap { $0.isEmpty ? nil : String($0.prefix(maxDescriptionLength)) }
        let label = command.flatMap(programLabel(fromCommand:)) ?? kind
        return BackgroundTaskDetail(kind: kind, label: label, description: description, startedAt: startedAt)
    }

    /// A segment that starts with one of these only sets up the shell.
    private static let setupWords: Set<String> = [
        "cd", "pushd", "popd", "export", "source", ".", "set", "setopt", "unset", "trap",
    ]
    /// Quick preparation steps (`rm -f out.jsonl && python3 job.py`): they
    /// finish instantly, so they name the robot only if nothing follows them.
    private static let preparationWords: Set<String> = [
        "rm", "mkdir", "touch", "rmdir", "mktemp", "clear", "true", ":", "echo", "printf",
    ]
    /// Prefixes that wrap the real program.
    private static let launcherWords: Set<String> = [
        "env", "nohup", "time", "exec", "command", "builtin", "caffeinate",
        "until", "while", "for", "if", "then", "do", "else", "{", "(", "!",
    ]
    private static let interpreterWords: Set<String> = [
        "python", "python3", "node", "bash", "sh", "zsh", "ruby", "perl",
        "npm", "npx", "pnpm", "yarn", "bun", "uv", "swift", "make", "cargo",
        "go", "git", "xcodebuild", "pytest", "deno", "tsx",
    ]

    /// "swift build", "make audit", "python3 server.py", "sleep" — the program
    /// and, for well-known runners, the first plain argument. Environment
    /// assignments, `cd … &&` prefixes and shell keywords are skipped. Only
    /// plain word-like tokens are kept, so a quoted secret never becomes a label.
    public static func programLabel(fromCommand command: String) -> String? {
        let separators = CharacterSet(charactersIn: ";|&\n")
        let hasForLoop = command.components(separatedBy: separators).contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("for ")
        }
        var preparation: String?
        for segment in command.components(separatedBy: separators) {
            var words = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            // `for n in …` names a loop variable, not the launched program.
            if hasForLoop, words.first == "for" { continue }
            if hasForLoop, let first = words.first, first == "done" || first == "wait" { continue }
            if let first = words.first, setupWords.contains(first) { continue }
            while let first = words.first,
                  launcherWords.contains(first) || first.contains("=") || first.hasPrefix("-") {
                words.removeFirst()
            }
            guard let program = words.first.map(basename), isPlainToken(program) else { continue }
            if hasForLoop, program == "sleep" { continue } // polling setup, not the monitored workload
            if preparationWords.contains(program) {
                if preparation == nil { preparation = String(program.prefix(maxLabelLength)) }
                continue
            }
            if interpreterWords.contains(program),
               let argument = words.dropFirst().first(where: { !$0.hasPrefix("-") }).map(basename),
               isPlainToken(argument) {
                return String("\(program) \(argument)".prefix(maxLabelLength))
            }
            return String(program.prefix(maxLabelLength))
        }
        return preparation
    }

    private static func basename(_ token: String) -> String {
        token.split(separator: "/").last.map(String.init) ?? token
    }

    private static func isPlainToken(_ token: String) -> Bool {
        guard !token.isEmpty, token.count <= 24 else { return false }
        return token.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "._-+".unicodeScalars.contains($0)
        } && token.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    /// Claude Code writes a background task's stdout to
    /// `…/<session>/tasks/<taskId>.output`; the path names the task exactly.
    public static func taskId(fromOutputPath path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[parts.count - 2] == "tasks" else { return nil }
        let file = parts[parts.count - 1]
        guard file.hasSuffix(".output") else { return nil }
        let id = file.dropLast(".output".count)
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return nil
        }
        return String(id)
    }
}

/// Pure attribution of live processes to Claude background tasks.
///
/// A background task's shell is a DESCENDANT of the session's `claude`
/// process whose stdout is the task's output file. That link is exact — no
/// command-line matching — and it proves the process was launched by the
/// agent, not by the owner in a side terminal. The task's usage is the sum over
/// that shell's whole subtree (the shell itself is idle; `swift build`,
/// `pytest`, … run beneath it).
public enum BackgroundProcessAttribution {
    public struct ProcessSample: Equatable, Sendable {
        public let pid: Int
        public let ppid: Int
        public let cpuNanoseconds: UInt64
        public let memoryBytes: UInt64
        public let stdoutPath: String?

        public init(pid: Int, ppid: Int, cpuNanoseconds: UInt64, memoryBytes: UInt64, stdoutPath: String?) {
            self.pid = pid
            self.ppid = ppid
            self.cpuNanoseconds = cpuNanoseconds
            self.memoryBytes = memoryBytes
            self.stdoutPath = stdoutPath
        }
    }

    public struct TaskUsage: Equatable, Sendable {
        public let rootPid: Int
        public let processCount: Int
        public let cpuNanoseconds: UInt64
        public let memoryBytes: UInt64
    }

    /// Descendants of `sessionPid`, breadth-first, bounded against a
    /// malformed/cyclic table.
    public static func descendants(of sessionPid: Int, in children: [Int: [Int]], limit: Int = 4096) -> [Int] {
        var result: [Int] = []
        var seen: Set<Int> = [sessionPid]
        var queue = children[sessionPid] ?? []
        while !queue.isEmpty, result.count < limit {
            let pid = queue.removeFirst()
            guard seen.insert(pid).inserted else { continue }
            result.append(pid)
            queue.append(contentsOf: children[pid] ?? [])
        }
        return result
    }

    /// Usage per task id among the session's descendants. The task's ROOT is
    /// its topmost process writing to the task's output file; the subtree below
    /// it counts toward the task, stopping at any nested root of a different
    /// task so no process is counted twice.
    public static func attribute(samples: [ProcessSample], sessionPid: Int) -> [String: TaskUsage] {
        var byPid: [Int: ProcessSample] = [:]
        var children: [Int: [Int]] = [:]
        for sample in samples {
            byPid[sample.pid] = sample
            children[sample.ppid, default: []].append(sample.pid)
        }
        let descendantPids = descendants(of: sessionPid, in: children)
        let taskOf: [Int: String] = descendantPids.reduce(into: [:]) { result, pid in
            if let path = byPid[pid]?.stdoutPath, let id = BackgroundProcessRules.taskId(fromOutputPath: path) {
                result[pid] = id
            }
        }
        var usage: [String: TaskUsage] = [:]
        for pid in descendantPids {
            guard let task = taskOf[pid] else { continue }
            // Topmost only: a parent writing to the same file owns this subtree.
            if let parent = byPid[pid]?.ppid, taskOf[parent] == task { continue }
            var cpu: UInt64 = 0
            var memory: UInt64 = 0
            var count = 0
            var stack = [pid]
            var seen: Set<Int> = []
            while let current = stack.popLast(), count < 4096 {
                guard seen.insert(current).inserted, let sample = byPid[current] else { continue }
                if current != pid, let other = taskOf[current], other != task { continue }
                cpu &+= sample.cpuNanoseconds
                memory &+= sample.memoryBytes
                count += 1
                stack.append(contentsOf: children[current] ?? [])
            }
            if let existing = usage[task] {
                // Two roots for one task (it forked a detached writer): merge.
                usage[task] = TaskUsage(
                    rootPid: min(existing.rootPid, pid),
                    processCount: existing.processCount + count,
                    cpuNanoseconds: existing.cpuNanoseconds &+ cpu,
                    memoryBytes: existing.memoryBytes &+ memory
                )
            } else {
                usage[task] = TaskUsage(rootPid: pid, processCount: count, cpuNanoseconds: cpu, memoryBytes: memory)
            }
        }
        return usage
    }

    /// CPU percent of one core between two cumulative readings. A subtree that
    /// lost a finished child reports LESS cumulative time than before; that is
    /// not negative work, so it reads as 0 rather than a nonsense value.
    public static func cpuPercent(previousNanoseconds: UInt64, currentNanoseconds: UInt64, elapsedSeconds: Double) -> Double? {
        guard elapsedSeconds > 0.05, elapsedSeconds.isFinite else { return nil }
        guard currentNanoseconds >= previousNanoseconds else { return 0 }
        let delta = Double(currentNanoseconds - previousNanoseconds) / 1_000_000_000
        return max(0, (delta / elapsedSeconds) * 100)
    }
}
