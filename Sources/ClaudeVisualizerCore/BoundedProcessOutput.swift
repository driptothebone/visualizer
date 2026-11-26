import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Captures a small subprocess response without writing it to disk. Nonblocking
/// reads keep both the deadline and byte limit enforceable while the child runs.
public enum BoundedProcessOutput {
    public static func read(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        maximumBytes: Int,
        isCancelled: () -> Bool = { false }
    ) -> Data? {
        guard timeout.isFinite, timeout > 0, maximumBytes > 0, !isCancelled() else { return nil }
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        let fd = pipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        do { try process.run() } catch { return nil }
        // Only the child keeps a writer; otherwise EOF could never be observed.
        try? pipe.fileHandleForWriting.close()
        defer {
            if process.isRunning {
                process.terminate()
                let terminationDeadline = ProcessInfo.processInfo.systemUptime + 0.25
                while process.isRunning, ProcessInfo.processInfo.systemUptime < terminationDeadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                if process.isRunning {
                    let killResult = kill(process.processIdentifier, SIGKILL)
                    if killResult == 0 {
                        let killDeadline = ProcessInfo.processInfo.systemUptime + 0.25
                        while process.isRunning, ProcessInfo.processInfo.systemUptime < killDeadline {
                            Thread.sleep(forTimeInterval: 0.005)
                        }
                    }
                }
            }
        }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: min(64 * 1024, maximumBytes))
        var reachedEOF = false
        while true {
            guard !isCancelled(), ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            if !reachedEOF {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, bytes.count)
                }
                if count > 0 {
                    guard count <= maximumBytes - output.count else { return nil }
                    output.append(contentsOf: buffer.prefix(count))
                    // Drain bursts without sleeping, but recheck the deadline
                    // and cancellation between every bounded chunk.
                    continue
                } else if count == 0 {
                    reachedEOF = true
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    return nil
                }
            }
            if reachedEOF, !process.isRunning {
                return process.terminationStatus == 0 ? output : nil
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}
