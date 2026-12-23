import Foundation
#if canImport(Darwin)
import CryptoKit
import Darwin
#elseif canImport(Glibc)
import Crypto
import Glibc
#endif

/// A read-only `identify` reply from the actual process behind a live lock.
/// Stock Hermes exposes the launch store's epoch directly. For a secondary,
/// it publishes the served home and the same boot UUID that it writes with
/// that home's own (independently incremented) epoch in `runtime_epoch`.
public struct HermesGatewayOwner: Decodable, Sendable {
    private struct Profile: Decodable { let home: String }
    private let kind: String
    private let pid: Int
    private let startTime: Double
    private let launchHome: String
    private let instanceId: String
    private let authorityEpoch: Int64
    private let runtimeProtocol: Int
    private let state: String
    private let drainReason: String?
    private let servedProfiles: [Profile]

    private enum CodingKeys: String, CodingKey {
        case kind, pid, startTime, instanceId, authorityEpoch, runtimeProtocol, state, drainReason, servedProfiles
        case launchHome = "hermesHome" // JSONDecoder converts the wire key hermes_home from snake case.
    }

    func owns(profileHome: URL, instanceID: String, epoch: Int64) -> Bool {
        let home = Self.canonical(profileHome)
        return instanceId == instanceID && servedProfiles.contains { $0.home == home }
            && (home != launchHome || epoch == authorityEpoch)
    }

    /// Memoized only within one scan; served homes can change without a DB
    /// write, and an old response is never proof of a live admission.
    public struct Probe {
        private struct Key: Hashable { let home: String; let pid: Int; let startedAt: Double }
        private enum Answer { case known(HermesGatewayOwner), unknown }
        private var answers: [Key: Answer] = [:]
        private let root: URL
        private let deadline: ConnectionDeadline

        public init(root: URL) {
            self.root = root
            // The caller creates the probe when an admission first needs one.
            deadline = ConnectionDeadline(seconds: 0.5)
        }

        public mutating func owner(of lock: HermesSessionRules.GatewayLock, profileHome: URL) -> HermesGatewayOwner? {
            guard !lock.isMaintenance else { return nil }
            // Standalone gateways answer at their profile; the shared gateway
            // answers at the root. The peer PID must match before any request.
            for url in [profileHome, root] {
                let home = HermesGatewayOwner.canonical(url)
                let key = Key(home: home, pid: lock.pid, startedAt: lock.startedAt)
                let answer: Answer
                if let cached = answers[key] {
                    answer = cached
                } else {
                    answer = HermesGatewayOwner.identify(home: home, lock: lock, budget: deadline)
                        .map(Answer.known) ?? .unknown
                    answers[key] = answer
                }
                if case .known(let owner) = answer { return owner }
            }
            return nil
        }
    }

    /// Hermes reports, and hashes into its short socket path, the home as
    /// Python resolves it: the physical path. Foundation's
    /// `resolvingSymlinksInPath` drops macOS's `/private` prefix, so under
    /// `/private/var` or `/private/tmp` it never equals what Hermes sends.
    private static func canonical(_ url: URL) -> String {
        VisualizerCLILocal.physicalPath(url) ?? url.standardizedFileURL.path
    }

    private struct Reply: Decodable {
        let ok: Bool
        let `protocol`: Int
        let id: Int
        let result: HermesGatewayOwner
    }

    private static func identify(home: String, lock: HermesSessionRules.GatewayLock,
                                 budget: ConnectionDeadline) -> HermesGatewayOwner? {
        guard budget.remaining() > 0, let path = socketPath(home: home),
              var address = try? ControlSocketAddress.make(path: path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        #if canImport(Darwin)
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return nil }
        #endif
        // A local nonblocking connect is immediate or unknown. Never wait on
        // an unresponsive gateway's accept queue while scanning profiles.
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0, sameUserPeerPID(fd) == lock.pid else { return nil }
        let request = Array("{\"protocol\":1,\"verb\":\"identify\",\"id\":1}\n".utf8)
        guard request.withUnsafeBytes({ Darwin.send(fd, $0.baseAddress, $0.count, 0) }) == request.count else { return nil }
        let deadline = ConnectionDeadline(seconds: min(0.15, budget.remaining()))
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while ControlIO.waitReadable(fd, deadline: deadline) {
            let count = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            guard count > 0, received.count + count <= 512 * 1024 else { return nil }
            received.append(contentsOf: chunk.prefix(count))
            guard let newline = received.firstIndex(of: 10) else { continue }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let reply = try? decoder.decode(Reply.self, from: received.prefix(upTo: newline)),
                  reply.ok, reply.protocol == 1, reply.id == 1 else { return nil }
            let owner = reply.result
            guard owner.runtimeProtocol == 1, owner.kind == "hermes-gateway", owner.pid == lock.pid,
                  abs(owner.startTime / 100 - lock.startedAt) <= 1, owner.launchHome == home,
                  !owner.instanceId.isEmpty, owner.authorityEpoch > 0,
                  owner.state == "ready" || (owner.state == "draining" && owner.drainReason == "restart_wait")
            else { return nil }
            return owner
        }
        return nil
    }

    private static func sameUserPeerPID(_ fd: Int32) -> Int? {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return nil }
        return Int(pid)
        #elseif canImport(Glibc)
        // Linux ucred consists of pid_t, uid_t, gid_t (three 32-bit fields).
        var credentials = [UInt32](repeating: 0, count: 3)
        var size = socklen_t(credentials.count * MemoryLayout<UInt32>.size)
        let result = credentials.withUnsafeMutableBytes { getsockopt(fd, SOL_SOCKET, SO_PEERCRED, $0.baseAddress, &size) }
        guard result == 0, size == 12, credentials[1] == geteuid() else { return nil }
        return Int(Int32(bitPattern: credentials[0]))
        #endif
    }

    private static func socketPath(home: String) -> String? {
        func privateNode(_ info: stat, type: mode_t) -> Bool {
            info.st_uid == geteuid() && info.st_mode & S_IFMT == type && info.st_mode & 0o077 == 0
        }
        let direct = home + "/gateway.sock"
        var info = stat()
        if lstat(direct, &info) == 0 { return privateNode(info, type: mode_t(S_IFSOCK)) ? direct : nil }
        guard errno == ENOENT else { return nil }
        // Hermes publishes an owner-only pointer when the ordinary path
        // cannot fit in sockaddr_un. Never follow a link or wait on a FIFO.
        let fd = open(home + "/gateway.sock.path", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, privateNode(info, type: mode_t(S_IFREG)) else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4097)
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count > 0, count <= 4096,
              let path = String(bytes: buffer.prefix(count), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let hash = SHA256.hash(data: Data(home.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        guard url.lastPathComponent == "control.sock", parent.lastPathComponent == "hermes-gw-\(hash)",
              lstat(parent.path, &info) == 0, privateNode(info, type: mode_t(S_IFDIR)),
              lstat(path, &info) == 0, privateNode(info, type: mode_t(S_IFSOCK)) else { return nil }
        return path
    }
}
