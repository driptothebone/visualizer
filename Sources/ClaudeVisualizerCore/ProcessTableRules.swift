import Foundation

/// One row of the kernel's process table, as the scanner needs it.
///
/// #134: the scan lanes asked `/usr/bin/pgrep` (Claude every second, Codex
/// every three seconds) and `/bin/ps` (Hermes every three seconds) for PIDs, a
/// fork + exec + temp file per question. Both tools read the same kernel table
/// the app can read itself in one `sysctl(KERN_PROC_ALL)` call
/// (`KernelProcessTable` in the app); these rules pick the same rows the tools
/// printed.
public struct ProcessTableEntry: Equatable, Sendable {
    public let pid: Int
    /// The effective user ID (`kp_eproc.e_ucred.cr_uid`).
    public let effectiveUID: UInt32
    /// The kernel's short process name (`p_comm`, at most 16 bytes): what
    /// `pgrep` matches without `-f`.
    public let name: String

    public init(pid: Int, effectiveUID: UInt32, name: String) {
        self.pid = pid
        self.effectiveUID = effectiveUID
        self.name = name
    }
}

public enum ProcessTableRules {
    /// `pgrep -x <name>`: every process, of any user, whose kernel name is
    /// exactly `name`, in table order. PID 0 (the kernel) is never a match.
    public static func pids(named name: String, in table: [ProcessTableEntry]) -> [Int] {
        table.compactMap { $0.pid > 0 && $0.name == name ? $0.pid : nil }
    }

    /// `ps -x -o pid=`: every process whose effective user is `uid`, with or
    /// without a terminal, in table order.
    public static func pids(ownedBy uid: UInt32, in table: [ProcessTableEntry]) -> [Int] {
        table.compactMap { $0.pid > 0 && $0.effectiveUID == uid ? $0.pid : nil }
    }

    /// The bounded form the callers used on the tools' output: more matches
    /// than `maximumCount` is not trusted (nil), exactly like an over-long
    /// `pgrep`/`ps` listing (`HermesProcessList.parsePIDs`).
    public static func bounded(_ pids: [Int], maximumCount: Int) -> [Int]? {
        guard maximumCount > 0, pids.count <= maximumCount,
              pids.allSatisfy({ $0 > 0 && $0 <= Int(Int32.max) }) else { return nil }
        return pids
    }
}
