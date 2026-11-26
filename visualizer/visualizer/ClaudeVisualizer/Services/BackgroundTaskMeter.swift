import Darwin
import Foundation
import ClaudeVisualizerCore

/// Meters the processes behind Claude background shells/monitors (s125).
///
/// The transcript says WHICH background tasks are open; this finds the live
/// process tree behind each one and measures it, so Blob World can show a side
/// script as its own robot with real CPU and memory. Attribution is exact and
/// lives in Core (`BackgroundProcessAttribution`): a task's shell is a
/// descendant of the session's `claude` process whose stdout is that task's
/// `tasks/<id>.output` file.
///
/// Cost: nothing at all unless a session has an open background task; then one
/// `sysctl` process-table read per full scan plus three cheap `libproc` calls
/// per descendant of those sessions (typically a handful).
final class BackgroundTaskMeter {
    private struct Reading {
        let cpuNanoseconds: UInt64
        let at: Date
    }

    private var readings: [String: Reading] = [:]
    private var seen: Set<String> = []
    private let ticksToNanoseconds: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        guard timebase.denom != 0 else { return 1 }
        return Double(timebase.numer) / Double(timebase.denom)
    }()

    func annotate(_ sessions: [ClaudeSession], now: Date = Date()) -> [ClaudeSession] {
        let meteredIndices = sessions.indices.filter {
            sessions[$0].isAlive && sessions[$0].pid > 1 && !sessions[$0].backgroundTasks.isEmpty
        }
        guard !meteredIndices.isEmpty, let table = Self.processTable() else {
            if meteredIndices.isEmpty {
                readings.removeAll()
                seen.removeAll()
            }
            return sessions
        }

        var children: [Int: [Int]] = [:]
        for (pid, ppid) in table { children[ppid, default: []].append(pid) }

        var result = sessions
        var liveKeys: Set<String> = []
        for index in meteredIndices {
            let sessionPid = result[index].pid
            let samples = BackgroundProcessAttribution
                .descendants(of: sessionPid, in: children, limit: 512)
                .compactMap { sample(pid: $0, ppid: table[$0] ?? 0) }
            let usage = BackgroundProcessAttribution.attribute(samples: samples, sessionPid: sessionPid)

            result[index].backgroundTasks = result[index].backgroundTasks.map { task in
                var task = task
                let key = "\(sessionPid):\(task.id)"
                liveKeys.insert(key)
                guard let measured = usage[task.id] else {
                    task.processState = seen.contains(key) ? .exited : .unobserved
                    readings.removeValue(forKey: key)
                    return task
                }
                seen.insert(key)
                task.processState = .running
                task.pid = measured.rootPid
                task.memoryBytes = measured.memoryBytes
                if let previous = readings[key] {
                    task.cpuPercent = BackgroundProcessAttribution.cpuPercent(
                        previousNanoseconds: previous.cpuNanoseconds,
                        currentNanoseconds: measured.cpuNanoseconds,
                        elapsedSeconds: now.timeIntervalSince(previous.at)
                    ).map { ($0 * 10).rounded() / 10 }
                }
                readings[key] = Reading(cpuNanoseconds: measured.cpuNanoseconds, at: now)
                return task
            }
        }
        readings = readings.filter { liveKeys.contains($0.key) }
        seen.formIntersection(liveKeys)
        return result
    }

    private func sample(pid: Int, ppid: Int) -> BackgroundProcessAttribution.ProcessSample? {
        var usage = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(Int32(pid), RUSAGE_INFO_V2, $0)
            }
        }
        guard status == 0 else { return nil }
        let ticks = Double(usage.ri_user_time) + Double(usage.ri_system_time)
        return BackgroundProcessAttribution.ProcessSample(
            pid: pid,
            ppid: ppid,
            cpuNanoseconds: UInt64(max(0, ticks * ticksToNanoseconds)),
            memoryBytes: usage.ri_phys_footprint,
            stdoutPath: Self.stdoutPath(pid: pid)
        )
    }

    /// The vnode path behind fd 1, or nil for a pipe/tty/closed stdout.
    private static func stdoutPath(pid: Int) -> String? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(Int32(pid), 1, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvip.vip_path) { raw -> String? in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress, base.pointee != 0 else { return nil }
            return String(cString: base)
        }
    }

    /// pid → ppid for every process, from one `KERN_PROC_ALL` read.
    private static func processTable() -> [Int: Int]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        // The table can grow between the size probe and the read.
        size += 64 * MemoryLayout<kinfo_proc>.stride
        let capacity = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return nil }
        let count = min(capacity, size / MemoryLayout<kinfo_proc>.stride)
        var table: [Int: Int] = [:]
        table.reserveCapacity(count)
        for proc in procs.prefix(count) {
            table[Int(proc.kp_proc.p_pid)] = Int(proc.kp_eproc.e_ppid)
        }
        return table
    }
}
