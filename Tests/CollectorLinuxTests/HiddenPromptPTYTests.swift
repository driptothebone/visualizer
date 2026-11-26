import Foundation
import Glibc
import XCTest

/// The CLI's hidden prompt (`VisualizerCLISecrets.readHidden`, over the
/// `readpassphrase` stand-in) driven through a real pseudo-terminal.
///
/// The probe program (`LinuxPromptProbe`) runs as the session leader of its
/// own pseudo-terminal, so `/dev/tty` is that terminal; the test watches the
/// terminal's ECHO flag from outside. Only synthetic input is typed.
final class HiddenPromptPTYTests: XCTestCase {
    private struct Outcome {
        /// ECHO as seen before the prompt, while it waited, and after the
        /// program ended.
        var echoBefore = true
        var echoWhileWaiting = true
        var echoAfter = false
        var exitedNormally = false
        var exitCode: Int32 = -1
        var terminatedBySignal: Int32 = 0
        var output = ""
    }

    private func probeURL() throws -> URL {
        let candidates = [
            Bundle(for: Self.self).bundleURL.deletingLastPathComponent(),
            Bundle.main.bundleURL.deletingLastPathComponent(),
            URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().deletingLastPathComponent(),
        ]
        for folder in candidates {
            let url = folder.appendingPathComponent("LinuxPromptProbe")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw XCTSkip("LinuxPromptProbe was not built next to the test bundle")
    }

    private func echo(_ descriptor: Int32) -> Bool {
        var attributes = termios()
        XCTAssertEqual(tcgetattr(descriptor, &attributes), 0)
        return attributes.c_lflag & tcflag_t(ECHO) != 0
    }

    /// Runs the probe on a fresh pseudo-terminal. `typed` is sent once the
    /// prompt has turned echo off.
    private func run(typed: [UInt8]) throws -> Outcome {
        let probe = try probeURL()
        // `posix_openpt` and friends are not in Swift's Glibc view; the Linux
        // ioctls do the same (TIOCSPTLCK unlocks, TIOCGPTN names the slave).
        let master = open("/dev/ptmx", O_RDWR | O_NOCTTY)
        guard master >= 0 else { throw XCTSkip("no /dev/ptmx") }
        defer { Glibc.close(master) }
        var unlock: Int32 = 0
        XCTAssertEqual(ioctl(master, 0x4004_5431, &unlock), 0)
        var number: UInt32 = 0
        XCTAssertEqual(ioctl(master, 0x8004_5430, &number), 0)
        let slavePath = "/dev/pts/\(number)"
        // Held by the test (no controlling terminal taken) so the terminal's
        // settings stay readable after the program has gone.
        let observer = open(slavePath, O_RDWR | O_NOCTTY)
        XCTAssertGreaterThanOrEqual(observer, 0)
        defer { Glibc.close(observer) }

        var outcome = Outcome()
        outcome.echoBefore = echo(observer)

        var pipeEnds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&pipeEnds), 0)
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // A session leader's first open of a terminal makes it controlling.
        posix_spawn_file_actions_addopen(&actions, 0, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], 1)
        posix_spawn_file_actions_addclose(&actions, pipeEnds[0])
        posix_spawn_file_actions_addclose(&actions, pipeEnds[1])
        posix_spawn_file_actions_addclose(&actions, master)
        posix_spawn_file_actions_addclose(&actions, observer)
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(0x80))  // POSIX_SPAWN_SETSID

        var pid: pid_t = 0
        let path = probe.path
        let status = path.withCString { executable -> Int32 in
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), nil]
            defer { argv.forEach { free($0) } }
            return posix_spawn(&pid, executable, &actions, &attributes, &argv, environ)
        }
        Glibc.close(pipeEnds[1])
        defer { Glibc.close(pipeEnds[0]) }
        XCTAssertEqual(status, 0)
        guard status == 0 else { return outcome }

        // Wait (bounded) until the prompt has switched echo off.
        let deadline = Date().addingTimeInterval(10)
        while echo(observer) && Date() < deadline { usleep(10_000) }
        outcome.echoWhileWaiting = echo(observer)
        if !typed.isEmpty {
            _ = typed.withUnsafeBytes { Glibc.write(master, $0.baseAddress, typed.count) }
        }

        var waitStatus: Int32 = 0
        var finished = false
        let waitDeadline = Date().addingTimeInterval(10)
        while Date() < waitDeadline {
            if waitpid(pid, &waitStatus, WNOHANG) == pid { finished = true; break }
            usleep(10_000)
        }
        if !finished {
            kill(pid, SIGKILL)
            waitpid(pid, &waitStatus, 0)
            XCTFail("the probe did not finish")
        }
        outcome.echoAfter = echo(observer)
        if waitStatus & 0x7f == 0 {
            outcome.exitedNormally = true
            outcome.exitCode = (waitStatus >> 8) & 0xff
        } else {
            outcome.terminatedBySignal = waitStatus & 0x7f
        }
        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        while true {
            let count = Glibc.read(pipeEnds[0], &chunk, chunk.count)
            if count <= 0 { break }
            collected.append(contentsOf: chunk[0..<count])
        }
        outcome.output = String(decoding: collected, as: UTF8.self)
        return outcome
    }

    /// Control: an empty line completes the prompt; echo goes
    /// true → false → true.
    func testEmptyLineRestoresEcho() throws {
        let outcome = try run(typed: [0x0A])
        XCTAssertTrue(outcome.echoBefore)
        XCTAssertFalse(outcome.echoWhileWaiting, "the prompt reads with echo off")
        XCTAssertTrue(outcome.echoAfter)
        XCTAssertTrue(outcome.exitedNormally)
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertEqual(outcome.output.trimmingCharacters(in: .whitespacesAndNewlines), "result: empty")
    }

    /// Control: a typed line is returned and echo is restored.
    func testTypedLineRestoresEcho() throws {
        let outcome = try run(typed: Array("abc\n".utf8))
        XCTAssertFalse(outcome.echoWhileWaiting)
        XCTAssertTrue(outcome.echoAfter)
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertEqual(outcome.output.trimmingCharacters(in: .whitespacesAndNewlines), "result: 3 characters")
    }

    /// Ctrl-C at the prompt restores echo, and the program still ends by the
    /// signal (the default action), as with Apple's `readpassphrase`.
    func testInterruptRestoresEchoAndKeepsTheSignalsEffect() throws {
        let outcome = try run(typed: Array("ab".utf8) + [0x03])
        XCTAssertTrue(outcome.echoBefore)
        XCTAssertFalse(outcome.echoWhileWaiting)
        XCTAssertTrue(outcome.echoAfter, "Ctrl-C must leave the terminal with echo on")
        XCTAssertFalse(outcome.exitedNormally)
        XCTAssertEqual(outcome.terminatedBySignal, SIGINT)
        XCTAssertEqual(outcome.output, "", "an interrupted prompt returns nothing")
    }
}
