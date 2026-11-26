@testable import ClaudeVisualizerCore
import Foundation
import Glibc
import XCTest

/// The Linux stand-ins in `LinuxCompat.swift` keep Apple's meaning.
final class LinuxCompatTests: XCTestCase {
    func testJSONBooleansAreNotNumbers() throws {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(#"{"yes":true,"no":false,"one":1,"zero":0,"half":0.5}"#.utf8)) as? [String: Any])
        for key in ["yes", "no"] {
            XCTAssertEqual(CFGetTypeID(object[key] as CFTypeRef), CFBooleanGetTypeID(), key)
        }
        for key in ["one", "zero", "half"] {
            XCTAssertNotEqual(CFGetTypeID(object[key] as CFTypeRef), CFBooleanGetTypeID(), key)
        }
        XCTAssertTrue(CFNumberIsFloatType(object["half"] as! NSNumber))
        XCTAssertFalse(CFNumberIsFloatType(object["one"] as! NSNumber))
        XCTAssertNotEqual(CFGetTypeID(NSNumber(value: 1)), CFBooleanGetTypeID())
        XCTAssertEqual(CFGetTypeID(NSNumber(value: true)), CFBooleanGetTypeID())
    }

    func testRandomBytesFillTheBuffer() {
        var first = [UInt8](repeating: 0, count: 37)
        var second = [UInt8](repeating: 0, count: 37)
        XCTAssertEqual(SecRandomCopyBytes(kSecRandomDefault, first.count, &first), errSecSuccess)
        XCTAssertEqual(SecRandomCopyBytes(kSecRandomDefault, second.count, &second), errSecSuccess)
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(first, [UInt8](repeating: 0, count: 37))
    }

    func testPeerCredentialsOfAUnixSocket() {
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { Darwin.close(pair[0]); Darwin.close(pair[1]) }
        var uid: uid_t = 0
        var gid: gid_t = 0
        XCTAssertEqual(getpeereid(pair[0], &uid, &gid), 0)
        XCTAssertEqual(uid, geteuid())
        XCTAssertEqual(gid, getegid())
        XCTAssertEqual(getpeereid(-1, &uid, &gid), -1)
    }

    func testNoSigPipeMakesAClosedPeerAnError() {
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        var one: Int32 = 1
        // Module-qualified: Core's call sites resolve to Core's `setsockopt`
        // (it shadows Glibc's there); unqualified, this file would get Glibc's.
        XCTAssertEqual(ClaudeVisualizerCore.setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one,
                                                       socklen_t(MemoryLayout<Int32>.size)), 0)
        // A real option still reaches the kernel.
        XCTAssertEqual(ClaudeVisualizerCore.setsockopt(pair[0], SOL_SOCKET, SO_KEEPALIVE, &one,
                                                       socklen_t(MemoryLayout<Int32>.size)), 0)
        var kept: Int32 = 0
        var keptLength = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(pair[0], SOL_SOCKET, SO_KEEPALIVE, &kept, &keptLength), 0)
        XCTAssertEqual(kept, 1)
        // The sentinel never reaches the kernel as an option of its own.
        XCTAssertEqual(Glibc.setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)), -1)
        Darwin.close(pair[1])
        let byte: [UInt8] = [1]
        let written = byte.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, 1) }
        XCTAssertEqual(written, -1)
        XCTAssertEqual(errno, EPIPE)
        Darwin.close(pair[0])
    }

    func testExecutablePathContract() {
        var size: UInt32 = 0
        XCTAssertEqual(_NSGetExecutablePath(nil, &size), -1)
        XCTAssertGreaterThan(size, 1)
        var buffer = [CChar](repeating: 0, count: Int(size))
        XCTAssertEqual(_NSGetExecutablePath(&buffer, &size), 0)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: String(cString: buffer)))
        XCTAssertEqual(VisualizerCLILocal.liveExecutablePath().map { FileManager.default.fileExists(atPath: $0) }, true)
    }

    func testStatTimesAndSocketLengths() throws {
        let folder = try LinuxFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("stamp")
        try Data("x".utf8).write(to: file)
        // The `st_mtimespec` shim, read where Core reads it. Not by name here:
        // Swift 6.4.2 misses Core's extension members on Glibc's `stat` when
        // another file of this target is compiled before this one in the same
        // batch, so a direct `info.st_mtimespec` fails to compile depending on
        // how the target's files are split (it did once a test file was added).
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.5)],
                                              ofItemAtPath: file.path)
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        let stamp = try XCTUnwrap(CLILedgerDiscovery.regularFileStamp(file.path))
        XCTAssertEqual(stamp.modifiedMs, Int64(info.st_mtim.tv_sec) * 1000 + Int64(info.st_mtim.tv_nsec) / 1_000_000)
        XCTAssertEqual(stamp.modifiedMs, 1_700_000_000_500)
        XCTAssertEqual(stamp.size, 1)

        var v4 = sockaddr_in()
        v4.sin_len = 99
        XCTAssertEqual(Int(v4.sin_len), MemoryLayout<sockaddr_in>.size)
        var generic = sockaddr()
        generic.sa_family = sa_family_t(AF_INET6)
        XCTAssertEqual(Int(generic.sa_len), MemoryLayout<sockaddr_in6>.size)
    }

    /// macOS reaches a held folder through `/.vol/<dev>/<inode>` and moves
    /// the system temporary folders under its `private` root; Linux has
    /// neither. The held descriptor's `/proc/self/fd` link must reach the
    /// same folder, also after a rename, and a path is used as written.
    func testSecureDirectoryRouteFollowsTheHeldFolder() throws {
        let folder = try LinuxFixtures.temporaryFolder()
        let moved = folder.deletingLastPathComponent()
            .appendingPathComponent(folder.lastPathComponent + "-moved", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: moved)
        }
        let held = try SecureDirectory(folder)
        let route = try held.sqlitePath("probe")
        XCTAssertEqual(route, "/proc/self/fd/\(held.descriptor)/probe")
        XCTAssertThrowsError(try held.sqlitePath("../escape"))
        let database = folder.appendingPathComponent("x.db")
        XCTAssertEqual(SecureDirectory.sqlitePath(database), database.path)

        try FileManager.default.moveItem(at: folder, to: moved)
        try Data("x".utf8).write(to: URL(fileURLWithPath: try held.sqlitePath("probe")))
        XCTAssertEqual(try held.read("probe"), Data("x".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("probe").path))
    }

    func testMachineIdentityIsHashedOrUnknown() {
        let id = UsageLedgerMachineIdentity.stableMachineID(hostNameFallback: "fixture-host")
        XCTAssertFalse(id.isEmpty)
        if let raw = LinuxCompat.machineIdentifier() {
            XCTAssertNil(id.range(of: raw), "the machine ID is only ever stored hashed")
        }
    }

    func testLocalizedCopyAndFoundationGaps() {
        XCTAssertEqual(VisualizerLocalization.text("Today"), "Today")
        XCTAssertEqual(VisualizerLocalization.text("fixture-unknown-key"), "fixture-unknown-key")
        XCTAssertNil(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.fixture"))
        XCTAssertNil(VisualizerCLILocal.liveQuarantine(URL(fileURLWithPath: "/")), "no Gatekeeper on Linux: unknown")
    }
}
