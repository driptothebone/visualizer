import Foundation
import Darwin
import ClaudeVisualizerCore

/// #134: the kernel's process table, read in-process with one
/// `sysctl(KERN_PROC_ALL)` — the table `pgrep` and `ps` themselves read.
/// The scan lanes used to start one of those tools per question (Claude's
/// `pgrep -x claude` every second, Codex's `pgrep -x codex` and Hermes's
/// `ps -x -o pid=` every three seconds): a fork, an exec, a temp file and a
/// polling wait each time. `ProcessTableRules` (Core) picks the same rows the
/// tools printed. A sysctl cannot wedge, so this path needs no deadline.
enum KernelProcessTable {
    /// nil when the kernel refuses the read: the callers treat that exactly
    /// like a failed `pgrep`/`ps` run.
    nonisolated static func snapshot() -> [ProcessTableEntry]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        // The table can grow between the size probe and the read.
        size += 64 * MemoryLayout<kinfo_proc>.stride
        let capacity = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return nil }
        let count = min(capacity, size / MemoryLayout<kinfo_proc>.stride)
        var entries: [ProcessTableEntry] = []
        entries.reserveCapacity(count)
        for proc in procs.prefix(count) {
            // `p_comm` is a fixed C array (MAXCOMLEN + 1), NUL-terminated.
            let name = withUnsafeBytes(of: proc.kp_proc.p_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            entries.append(ProcessTableEntry(
                pid: Int(proc.kp_proc.p_pid),
                effectiveUID: UInt32(proc.kp_eproc.e_ucred.cr_uid),
                name: name
            ))
        }
        return entries
    }
}
