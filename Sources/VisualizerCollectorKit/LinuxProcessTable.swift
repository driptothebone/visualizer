import Foundation
import Glibc

/// The process table read from `/proc` (replaces the Mac's `pgrep`, `lsof`,
/// `ps` and `proc_pidinfo` probes). Read-only; it never signals, traces or
/// opens another process's memory, and it never reads a command line or an
/// environment (both can carry secrets).
///
/// Per process: the parent (`stat` field 4), the start time (`stat` field 22,
/// clock ticks since boot, plus `btime` from `/proc/stat`), the executable
/// (`exe`), the working directory (`cwd`) and the open files (`fd/*`). A
/// value that cannot be read (another user's process, a process that ended
/// mid-read, a kernel thread) is nil; it is never filled in from elsewhere.
///
/// `root` is injectable so tests read a fake `/proc` tree.
public struct LinuxProcessTable: ProcessTable {
    public let root: URL
    /// Clock ticks per second (`sysconf(_SC_CLK_TCK)`, 100 on Linux).
    public let ticksPerSecond: Double

    public init(root: URL = URL(fileURLWithPath: "/proc", isDirectory: true), ticksPerSecond: Double? = nil) {
        self.root = root
        self.ticksPerSecond = ticksPerSecond ?? Double(max(1, sysconf(Int32(_SC_CLK_TCK))))
    }

    public func processes() -> [CollectorProcess] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        let boot = bootTime()
        return names.compactMap { Int32($0) }.filter { $0 > 0 }.sorted().compactMap { read(pid: $0, boot: boot) }
    }

    public func process(pid: Int32) -> CollectorProcess? {
        guard pid > 0 else { return nil }
        return read(pid: pid, boot: bootTime())
    }

    /// Absolute paths only: sockets, pipes and anonymous inodes are not
    /// files, and a deleted file is no longer the file it was. Nil when the
    /// descriptor folder cannot be listed (not this user's process, or gone).
    public func openFilePaths(pid: Int32) -> [String]? {
        guard pid > 0 else { return nil }
        let folder = directory(pid).appendingPathComponent("fd", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var paths = Set<String>()
        for entry in entries where Int32(entry) != nil {
            guard let target = link(folder.appendingPathComponent(entry)),
                  target.hasPrefix("/"), !target.hasSuffix(" (deleted)") else { continue }
            paths.insert(target)
        }
        return paths.sorted()
    }

    // MARK: - Reading

    private func directory(_ pid: Int32) -> URL {
        root.appendingPathComponent(String(pid), isDirectory: true)
    }

    private func read(pid: Int32, boot: Double?) -> CollectorProcess? {
        let folder = directory(pid)
        // `stat` is world-readable for every process; no `stat`, no process.
        guard let text = try? String(contentsOf: folder.appendingPathComponent("stat"), encoding: .utf8),
              let fields = Self.statFields(text) else { return nil }
        let parent = fields.parentPID
        let startedAt: Date? = boot.flatMap { boot in
            fields.startTicks.map { Date(timeIntervalSince1970: boot + Double($0) / ticksPerSecond) }
        }
        return CollectorProcess(pid: pid, parentPID: parent, startedAt: startedAt,
                                executablePath: link(folder.appendingPathComponent("exe")),
                                workingDirectory: link(folder.appendingPathComponent("cwd")))
    }

    /// The fields after the command name. The name sits in parentheses and
    /// may itself hold spaces and parentheses, so the split starts after the
    /// LAST `)`. Returns nil for a line that is not a `stat` line.
    static func statFields(_ line: String) -> (parentPID: Int32, startTicks: UInt64?)? {
        guard let close = line.lastIndex(of: ")") else { return nil }
        let rest = line[line.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
        // rest[0] is field 3 (state), rest[1] field 4 (ppid), rest[19] field 22 (starttime).
        guard rest.count >= 2, let parent = Int32(rest[1]) else { return nil }
        let ticks = rest.count > 19 ? UInt64(rest[19].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        return (parent, ticks)
    }

    /// Seconds since 1970 at boot (`btime` in `/proc/stat`), or nil.
    private func bootTime() -> Double? {
        guard let text = try? String(contentsOf: root.appendingPathComponent("stat"), encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("btime ") {
            return Double(line.dropFirst("btime ".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    /// A symlink's target text, unresolved (`/proc` links name the real
    /// path), or nil when it cannot be read.
    private func link(_ url: URL) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(url.path, &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        buffer[count] = 0
        return String(cString: buffer)
    }
}
