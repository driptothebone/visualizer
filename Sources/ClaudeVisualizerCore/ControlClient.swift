#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// How the CLI reaches the app. Production is `ControlClient` over the control
/// socket; tests may substitute anything that answers the same way.
public protocol ControlTransport: AnyObject {
    func send(command: String, args: [String: Any]) -> ControlReply
}

/// The CLI half of the local control channel.
///
/// It authenticates the socket before it sends anything, because a request
/// can carry a secret (`peer key set`, `providers key set`): the socket's
/// folder must be private to this user (pinned with `SecureDirectory`), the
/// socket file must be this user's socket, and the process that accepted the
/// connection must run as this user (getpeereid). A socket planted by another
/// account in a shared folder is therefore never sent a key.
///
/// Every failure maps to one stable code and exit (docs/CLI.md):
/// `not_running` (3), `socket_denied` (3), `socket_path_invalid` (2),
/// `timeout` (3), `connection_closed` (1), `malformed_reply` (1).
public final class ControlClient: ControlTransport {
    /// The exact sentence an agent and a person see when the app is not running.
    public static let notRunningMessage = "visualizer is not running. Start it with: visualizer launch"

    public let socketURL: URL
    public let responseTimeout: TimeInterval
    public let sendTimeout: TimeInterval

    public init(socketURL: URL,
                responseTimeout: TimeInterval = TimeInterval(ControlChannel.responseTimeoutSeconds),
                sendTimeout: TimeInterval = 10) {
        self.socketURL = socketURL
        self.responseTimeout = responseTimeout
        self.sendTimeout = sendTimeout
    }

    public static let notRunning = ControlFailure.unavailable(ControlClientError.notRunning, notRunningMessage)

    public func send(command: String, args: [String: Any]) -> ControlReply {
        let request: Data
        do {
            request = try ControlWire.encode(ControlWire.Request(command: command, args: args))
        } catch {
            return .failure(.usage("invalid_arguments", "The command's arguments could not be encoded."))
        }
        guard request.count <= ControlChannel.maximumRequestBytes else {
            return .failure(.usage("request_too_large", "The request is larger than \(ControlChannel.maximumRequestBytes / 1024) KiB."))
        }
        let descriptor: Int32
        switch connectToApp() {
        case .failure(let failure): return .failure(failure)
        case .success(let connected): descriptor = connected
        }
        defer { close(descriptor) }

        // A server that refuses at once (busy, browser-shaped) may close before
        // the request is fully written; its answer is still waiting to be read.
        _ = writeAll(request, to: descriptor)
        return readReply(from: descriptor)
    }

    // MARK: - Connecting

    /// Pins the folder, checks the socket file, connects through the volume
    /// route and checks the peer's user.
    func connectToApp() -> Result<Int32, ControlFailure> {
        let parent = socketURL.deletingLastPathComponent()
        var parentInfo = stat()
        if lstat(parent.path, &parentInfo) != 0 {
            switch errno {
            case ENOENT, ENOTDIR: return .failure(Self.notRunning)
            case EACCES, EPERM: return .failure(Self.denied("This process may not open visualizer's folder (a sandbox may be blocking it)."))
            default: return .failure(Self.notRunning)
            }
        }
        let location: ControlSocketLocation
        do {
            location = try ControlSocketLocation(socketURL: socketURL, create: false)
        } catch ControlSocketError.pathTooLong {
            return .failure(Self.pathInvalid("The control socket's path is too long for macOS."))
        } catch ControlSocketError.notASocket {
            return .failure(Self.pathInvalid("The control socket path does not name a socket file."))
        } catch {
            return .failure(Self.denied("The control socket's folder is not private to this user, or cannot be opened."))
        }
        switch (try? location.entry()) ?? .missing {
        case .missing:
            return .failure(Self.notRunning)
        case .foreignSocket:
            return .failure(Self.denied("The control socket belongs to another user."))
        case .other:
            return .failure(Self.pathInvalid("The control socket path names something that is not a socket."))
        case .ownSocket:
            break
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            return .failure(.failed(ControlClientError.connectionClosed, "Could not create a socket (error \(errno))."))
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(descriptor)
            return .failure(.failed(ControlClientError.connectionClosed, "Could not prepare the socket."))
        }
        guard var address = try? ControlSocketAddress.make(path: location.routePath) else {
            close(descriptor)
            return .failure(Self.pathInvalid("The control socket's path is too long for macOS."))
        }
        var connected: Int32 = -1
        repeat {
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        } while connected != 0 && errno == EINTR
        guard connected == 0 else {
            let code = errno
            close(descriptor)
            switch code {
            case ECONNREFUSED, ENOENT:
                return .failure(Self.notRunning)
            case EACCES, EPERM:
                return .failure(Self.denied("This process may not use visualizer's control socket (a sandbox may be blocking it)."))
            default:
                return .failure(.unavailable(ControlClientError.notRunning,
                                             "\(Self.notRunningMessage) (the connection failed with error \(code))"))
            }
        }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == geteuid() else {
            close(descriptor)
            return .failure(Self.denied("The process behind the control socket is not running as this user."))
        }
        return .success(descriptor)
    }

    static func denied(_ message: String) -> ControlFailure {
        .unavailable(ControlClientError.socketDenied, message)
    }

    static func pathInvalid(_ message: String) -> ControlFailure {
        .usage(ControlClientError.socketPathInvalid, message)
    }

    // MARK: - Exchange

    private func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        var timeout = timeval(tv_sec: Int(sendTimeout), tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(descriptor, base.advanced(by: offset), raw.count - offset, 0)
                if sent > 0 {
                    offset += sent
                    continue
                }
                if sent < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    private func readReply(from descriptor: Int32) -> ControlReply {
        let deadline = ConnectionDeadline(seconds: responseTimeout)
        let limit = ControlChannel.maximumResponseBytes
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 256 * 1024)
        reading: while true {
            guard ControlIO.waitReadable(descriptor, deadline: deadline) else { return .failure(timeoutFailure) }
            let count = chunk.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                received.append(contentsOf: chunk[0..<count])
                if received.count > limit {
                    return .failure(.failed(ControlClientError.malformedReply,
                                            "The answer was larger than \(limit / (1024 * 1024)) MiB."))
                }
                continue
            }
            if count == 0 { break reading }
            switch errno {
            case EINTR:
                continue
            case EAGAIN, EWOULDBLOCK:
                return .failure(timeoutFailure)
            default:
                // ECONNRESET after a complete answer still leaves the answer.
                break reading
            }
        }
        guard !received.isEmpty else {
            return .failure(.failed(ControlClientError.connectionClosed,
                                    "visualizer closed the connection without answering."))
        }
        guard let reply = ControlWire.decodeReply(received) else {
            return .failure(.failed(ControlClientError.malformedReply, "visualizer's answer could not be read."))
        }
        return reply
    }

    private var timeoutFailure: ControlFailure {
        .unavailable(ControlClientError.timeout, "visualizer did not answer within \(Int(responseTimeout)) seconds.")
    }
}
