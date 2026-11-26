#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Plan 5 — the bounded stdio child runner.
///
/// Every capacity connector talks to a provider CLI over stdio, and every one of
/// those conversations is bounded the same way: an ABSOLUTE first-party
/// executable (never a shell, never a PATH lookup), an explicitly constructed
/// minimal environment (nothing is inherited), exactly one child in its own
/// process group, hard byte caps on stdout and stderr, an initialize/request/
/// session deadline, cancellation that kills the whole group, and a reap that
/// leaves no grandchild behind.
public struct BoundedStdioChildSpec: Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let environment: [String: String]
    public let workingDirectory: String?
    public let maximumStdoutBytes: Int
    public let maximumStderrBytes: Int

    public init(
        executablePath: String,
        arguments: [String] = [],
        environment: [String: String],
        workingDirectory: String? = nil,
        maximumStdoutBytes: Int,
        maximumStderrBytes: Int
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.maximumStdoutBytes = max(1, maximumStdoutBytes)
        self.maximumStderrBytes = max(1, maximumStderrBytes)
    }

    /// A bare name would be resolved against PATH, so it is refused outright.
    public var executableIsAbsolute: Bool { executablePath.hasPrefix("/") }

    /// No shell is ever placed between this process and the provider binary.
    public var usesShell: Bool {
        let name = (executablePath as NSString).lastPathComponent
        return ["sh", "bash", "zsh", "ksh", "csh", "tcsh", "dash"].contains(name)
    }
}

/// A cancellation signal that crosses an isolation boundary.
///
/// A connector's blocking read runs off its actor (and off the task that
/// requested it), so `Task.isCancelled` alone cannot stop it. The requester
/// flips this flag and the session's read loop tears the child's process group
/// down at the next bounded tick.
public final class BoundedStdioCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

public struct BoundedStdioChildResult: Sendable {
    public let stdout: Data
    public let stdoutByteCount: Int
    public let stderrByteCount: Int
    public let terminationStatus: Int32
    /// The child outlived its deadline and had to be killed.
    public let timedOut: Bool
    public let overflowedStdout: Bool
    public let overflowedStderr: Bool
    public let cancelled: Bool
    /// The child's process group no longer exists: no grandchild survived.
    public let processGroupReaped: Bool
}

public final class BoundedStdioChild {
    private let spec: BoundedStdioChildSpec

    private var pid: pid_t = -1
    private var pgid: pid_t = -1
    private var stdinFD: Int32 = -1
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1

    private var stdoutBuffer = Data()
    private var consumedStdout = 0
    private var stdoutRead = 0
    private var stderrRead = 0
    private var overflowOut = false
    private var overflowErr = false

    private var leaderReaped = false
    private var leaderStatus: Int32 = -1

    public private(set) var isFinished = false
    public private(set) var result: BoundedStdioChildResult?
    public private(set) var startFailure: String?

    public init(spec: BoundedStdioChildSpec) {
        self.spec = spec
    }

    // MARK: Lifecycle

    public func start() {
        guard spec.executableIsAbsolute else {
            startFailure = "executableNotAbsolute"
            return
        }
        guard !spec.usesShell else {
            startFailure = "shellRefused"
            return
        }

        var inFDs: [Int32] = [-1, -1]
        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        guard pipe(&inFDs) == 0, pipe(&outFDs) == 0, pipe(&errFDs) == 0 else {
            startFailure = "pipeFailed"
            return
        }
        // A write to a dead child's stdin must not raise SIGPIPE in THIS process.
        #if canImport(Darwin)
        _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?
        #else
        LinuxCompat.ignoreBrokenPipeSignal()
        var actions = posix_spawn_file_actions_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_adddup2(&actions, inFDs[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outFDs[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errFDs[1], 2)
        for fd in [inFDs[1], outFDs[0], errFDs[0]] {
            posix_spawn_file_actions_addclose(&actions, fd)
        }
        if let workingDirectory = spec.workingDirectory {
            _ = posix_spawn_file_actions_addchdir_np(&actions, workingDirectory)
        }

        #if canImport(Darwin)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        // Own process group: kills target exactly this child's tree, never ours.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        #else
        // Linux has no POSIX_SPAWN_CLOEXEC_DEFAULT: close every descriptor
        // above stdio in the child instead (after the dup2s above).
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes)
        // Own process group: kills target exactly this child's tree, never ours.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        #endif
        posix_spawnattr_setpgroup(&attributes, 0)

        let argv = [spec.executablePath] + spec.arguments
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cargs.append(nil)
        var cenv: [UnsafeMutablePointer<CChar>?] = spec.environment
            .sorted { $0.key < $1.key }
            .map { strdup("\($0.key)=\($0.value)") }
        cenv.append(nil)

        var child: pid_t = 0
        let spawnResult = posix_spawn(&child, spec.executablePath, &actions, &attributes, &cargs, &cenv)

        for pointer in cargs.compactMap({ $0 }) { free(pointer) }
        for pointer in cenv.compactMap({ $0 }) { free(pointer) }
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)

        close(inFDs[0])
        close(outFDs[1])
        close(errFDs[1])

        guard spawnResult == 0 else {
            close(inFDs[1])
            close(outFDs[0])
            close(errFDs[0])
            startFailure = "spawnFailed(\(spawnResult))"
            return
        }

        pid = child
        pgid = child
        stdinFD = inFDs[1]
        stdoutFD = outFDs[0]
        stderrFD = errFDs[0]
        setNonBlocking(stdoutFD)
        setNonBlocking(stderrFD)
    }

    /// Writes to the child's stdin. Returns the bytes accepted, or -1 once the
    /// child's stdin is gone.
    @discardableResult
    public func write(_ data: Data) -> Int {
        guard stdinFD >= 0, !data.isEmpty else { return 0 }
        var written = 0
        let bytes = [UInt8](data)
        while written < bytes.count {
            let n = bytes.withUnsafeBufferPointer { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return Darwin.write(stdinFD, base.advanced(by: written), buffer.count - written)
            }
            if n <= 0 {
                if errno == EINTR { continue }
                return written
            }
            written += n
        }
        return written
    }

    public func closeStdin() {
        guard stdinFD >= 0 else { return }
        close(stdinFD)
        stdinFD = -1
    }

    /// Reads whatever the child has produced so far (bounded by the spec caps).
    @discardableResult
    public func readAvailable(timeout: TimeInterval) -> Data {
        _ = drain(timeout: timeout)
        let fresh = stdoutBuffer.subdata(in: consumedStdout..<stdoutBuffer.count)
        consumedStdout = stdoutBuffer.count
        return fresh
    }

    /// Drains until both streams close or the deadline passes, then kills and
    /// reaps whatever is left.
    public func finish(deadline: Date, grace: TimeInterval) -> BoundedStdioChildResult {
        guard pid > 0 else {
            let failure = BoundedStdioChildResult(
                stdout: Data(), stdoutByteCount: 0, stderrByteCount: 0, terminationStatus: -1,
                timedOut: false, overflowedStdout: false, overflowedStderr: false,
                cancelled: false, processGroupReaped: false
            )
            result = failure
            isFinished = true
            return failure
        }

        while Date() < deadline, stdoutFD >= 0 || stderrFD >= 0 {
            _ = drain(timeout: min(0.05, max(0, deadline.timeIntervalSinceNow)))
        }
        // Streams still open at the deadline means the child (or a descendant)
        // is holding them: the read is over.
        let outlivedReadWindow = stdoutFD >= 0 || stderrFD >= 0

        var hung = false
        if !reapLeaderIfExited() {
            hung = true
            terminateGroup(grace: grace)
        }
        drainBounded(seconds: 0.2)
        if !leaderReaped {
            reapLeaderIfExited()
        }
        waitForLeader(timeout: 1.0)
        let groupReaped = groupIsGone()
        closeAllStreams()

        let outcome = BoundedStdioChildResult(
            stdout: stdoutBuffer,
            stdoutByteCount: stdoutRead,
            stderrByteCount: stderrRead,
            terminationStatus: leaderStatus,
            timedOut: hung && outlivedReadWindow,
            overflowedStdout: overflowOut,
            overflowedStderr: overflowErr,
            cancelled: false,
            processGroupReaped: groupReaped
        )
        result = outcome
        isFinished = true
        return outcome
    }

    /// Cancellation is a first-class stop: SIGTERM the group, then SIGKILL, then
    /// reap. Nothing keeps reading after this returns.
    public func cancel(grace: TimeInterval) {
        guard pid > 0, !isFinished else { return }
        terminateGroup(grace: grace)
        waitForLeader(timeout: 1.0)
        let groupReaped = groupIsGone()
        stdoutBuffer = Data()
        consumedStdout = 0
        closeAllStreams()
        let outcome = BoundedStdioChildResult(
            stdout: Data(),
            stdoutByteCount: stdoutRead,
            stderrByteCount: stderrRead,
            terminationStatus: leaderStatus,
            timedOut: false,
            overflowedStdout: overflowOut,
            overflowedStderr: overflowErr,
            cancelled: true,
            processGroupReaped: groupReaped
        )
        result = outcome
        isFinished = true
    }

    deinit {
        if pid > 0, !isFinished {
            terminateGroup(grace: 0.2)
            waitForLeader(timeout: 0.5)
        }
        closeAllStreams()
    }

    // MARK: Internals

    private func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private func drainBounded(seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until, stdoutFD >= 0 || stderrFD >= 0 {
            _ = drain(timeout: 0.02)
        }
    }

    @discardableResult
    private func drain(timeout: TimeInterval) -> Bool {
        var pollSet: [pollfd] = []
        if stdoutFD >= 0 { pollSet.append(pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0)) }
        if stderrFD >= 0 { pollSet.append(pollfd(fd: stderrFD, events: Int16(POLLIN), revents: 0)) }
        guard !pollSet.isEmpty else { return false }
        let milliseconds = Int32(max(0, min(timeout, 1.0)) * 1000)
        guard poll(&pollSet, nfds_t(pollSet.count), milliseconds) > 0 else { return false }
        var produced = false
        for entry in pollSet where entry.revents != 0 {
            let fd = entry.fd
            if entry.revents & Int16(POLLIN | POLLHUP) != 0, consume(fd: fd) {
                produced = true
            }
        }
        return produced
    }

    private func consume(fd: Int32) -> Bool {
        let isStdout = fd == stdoutFD
        let streamCap = isStdout ? spec.maximumStdoutBytes : spec.maximumStderrBytes
        // Never read past twice the declared cap: the byte counters themselves
        // are bounded, so a flood cannot turn the counters into unbounded state.
        let allowance = streamCap * 2 - (isStdout ? stdoutRead : stderrRead)
        guard allowance > 0 else {
            closeStream(fd: fd)
            return false
        }
        var chunk = [UInt8](repeating: 0, count: min(16 * 1024, allowance))
        let count = Darwin.read(fd, &chunk, chunk.count)
        if count == 0 {
            closeStream(fd: fd)
            return false
        }
        if count < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return false }
            closeStream(fd: fd)
            return false
        }
        if isStdout {
            stdoutRead += count
            if stdoutBuffer.count < spec.maximumStdoutBytes {
                let room = spec.maximumStdoutBytes - stdoutBuffer.count
                stdoutBuffer.append(contentsOf: chunk[0..<min(room, count)])
            }
            if stdoutRead > spec.maximumStdoutBytes { overflowOut = true }
            if stdoutRead >= spec.maximumStdoutBytes * 2 { closeStream(fd: fd) }
        } else if fd == stderrFD {
            stderrRead += count
            if stderrRead > spec.maximumStderrBytes { overflowErr = true }
            if stderrRead >= spec.maximumStderrBytes * 2 { closeStream(fd: fd) }
        } else {
            return false
        }
        return true
    }

    private func closeStream(fd: Int32) {
        guard fd >= 0 else { return }
        close(fd)
        if fd == stdoutFD { stdoutFD = -1 }
        if fd == stderrFD { stderrFD = -1 }
    }

    private func closeAllStreams() {
        if stdinFD >= 0 { close(stdinFD); stdinFD = -1 }
        if stdoutFD >= 0 { close(stdoutFD); stdoutFD = -1 }
        if stderrFD >= 0 { close(stderrFD); stderrFD = -1 }
    }

    @discardableResult
    private func reapLeaderIfExited() -> Bool {
        guard !leaderReaped, pid > 0 else { return leaderReaped }
        var status: Int32 = 0
        let outcome = waitpid(pid, &status, WNOHANG)
        if outcome == pid {
            leaderStatus = Self.normalizedStatus(status)
            leaderReaped = true
            return true
        }
        if outcome == -1, errno == ECHILD {
            leaderReaped = true
            return true
        }
        return false
    }

    private func waitForLeader(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while !leaderReaped, Date() < deadline {
            _ = reapLeaderIfExited()
            if !leaderReaped { usleep(20_000) }
        }
        if !leaderReaped {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid {
                leaderStatus = Self.normalizedStatus(status)
                leaderReaped = true
            }
        }
    }

    /// SIGTERM the group, wait, then SIGKILL it. The negative PID is safe because
    /// the child was spawned into its OWN process group.
    private func terminateGroup(grace: TimeInterval) {
        guard pgid > 0 else { return }
        _ = kill(-pgid, SIGTERM)
        let deadline = Date().addingTimeInterval(max(0.01, grace))
        while Date() < deadline {
            if reapLeaderIfExited(), groupIsGone() { return }
            usleep(20_000)
        }
        _ = kill(-pgid, SIGKILL)
        let killDeadline = Date().addingTimeInterval(1.0)
        while Date() < killDeadline {
            if reapLeaderIfExited(), groupIsGone() { return }
            usleep(20_000)
        }
    }

    private func groupIsGone() -> Bool {
        guard pgid > 0 else { return false }
        if kill(-pgid, 0) == 0 { return false }
        return errno == ESRCH
    }

    private static func normalizedStatus(_ raw: Int32) -> Int32 {
        // A signal death reports 128 + signal, so a killed child is never
        // mistaken for a successful read.
        (raw & 0x7F) == 0 ? (raw >> 8) & 0xFF : 128 + (raw & 0x7F)
    }
}
