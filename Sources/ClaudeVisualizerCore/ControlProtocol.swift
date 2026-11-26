import Foundation

/// The local control channel between the `visualizer` command-line tool and
/// the running app (agent-cli lane).
///
/// It is a Unix domain socket in the app's private data folder, owner-only,
/// with a peer-UID check. It is never a TCP port, so nothing on the local
/// network, the tailnet or a browser page can reach it, whatever keys exist.
/// Settings and admin control live ONLY here; no HTTP listener routes them.
public enum ControlChannel {
    public static let socketFileName = "control.sock"
    public static let protocolVersion = 1
    /// One request line, bounded before it is parsed.
    public static let maximumRequestBytes = 256 * 1024
    /// One response document (a usage page is the largest).
    public static let maximumResponseBytes = 32 * 1024 * 1024
    /// Tests and isolated instances point the CLI at another socket.
    public static let socketEnvironmentKey = "VISUALIZER_CONTROL_SOCKET"
    /// How long the server waits for the request line.
    public static let requestReadTimeoutSeconds = 5
    /// How long the client waits for an answer (backups can take a while).
    public static let responseTimeoutSeconds = 180

    /// The socket the app serves and the CLI dials by default.
    public static func defaultSocketURL() -> URL {
        #if os(Linux)
        // The Linux collector's folder (`LinuxDataDirectory`); a Mac keeps the app's.
        return LinuxDataDirectory.url().appendingPathComponent(socketFileName)
        #else
        return VisualizerPaths.liveDirectory.appendingPathComponent(socketFileName)
        #endif
    }

    /// The socket to use: an explicit flag wins, then the environment, then
    /// the default.
    public static func socketURL(flag: String?, environment: [String: String]) -> URL {
        if let flag, !flag.isEmpty { return URL(fileURLWithPath: flag) }
        if let value = environment[socketEnvironmentKey], !value.isEmpty { return URL(fileURLWithPath: value) }
        return defaultSocketURL()
    }
}

/// Stable error codes the CLI itself produces (the app's own codes come from
/// the router). Documented in docs/CLI.md.
public enum ControlClientError {
    /// Nothing is listening on the control socket: visualizer is not running.
    public static let notRunning = "not_running"
    /// The socket exists but this process may not use it (another user's, or a sandbox).
    public static let socketDenied = "socket_denied"
    /// The socket path is too long for macOS, or not a socket.
    public static let socketPathInvalid = "socket_path_invalid"
    /// No answer within the client's time limit.
    public static let timeout = "timeout"
    /// The app closed the connection before answering.
    public static let connectionClosed = "connection_closed"
    /// The answer could not be read.
    public static let malformedReply = "malformed_reply"
    /// A destructive command without --yes and no terminal to ask on.
    public static let confirmationRequired = "confirmation_required"
}

/// The full CLI's exit-code contract, built on the read-only CLI's codes:
/// 0, 2, 3 and 5 keep their legacy meaning; 4 no longer covers "not found",
/// which is now 6; and 1 is new (the app tried and failed).
public enum VisualizerExit: Int32, CaseIterable, Sendable, Equatable {
    case ok = 0
    case failed = 1
    case usage = 2
    case unavailable = 3
    case refused = 4
    case partial = 5
    case notFound = 6

    public var explanation: String {
        switch self {
        case .ok: return "done"
        case .failed: return "the app tried and failed (for example a file or Keychain write)"
        case .usage: return "usage error: unknown command, flag or value"
        case .unavailable: return "unavailable: visualizer is not running, or the data is not available"
        case .refused: return "refused: needs --yes, conflicts with existing state, or not allowed"
        case .partial: return "answered with partial coverage; the answer is still printed"
        case .notFound: return "not found: no such key, setting, report or backup"
        }
    }
}

/// One refusal or failure, as the app states it. `code` is stable and
/// documented; `message` is plain English and never carries a secret or path.
public struct ControlFailure: Error, Equatable, Sendable {
    public let code: String
    public let message: String
    public let exit: VisualizerExit
    /// Extra machine-readable detail (for example the disclosure text).
    public let detail: [String: String]

    public init(code: String, message: String, exit: VisualizerExit, detail: [String: String] = [:]) {
        self.code = code
        self.message = message
        self.exit = exit
        self.detail = detail
    }

    public static func usage(_ code: String, _ message: String) -> ControlFailure {
        ControlFailure(code: code, message: message, exit: .usage)
    }
    public static func refused(_ code: String, _ message: String, detail: [String: String] = [:]) -> ControlFailure {
        ControlFailure(code: code, message: message, exit: .refused, detail: detail)
    }
    public static func notFound(_ code: String, _ message: String) -> ControlFailure {
        ControlFailure(code: code, message: message, exit: .notFound)
    }
    public static func unavailable(_ code: String, _ message: String) -> ControlFailure {
        ControlFailure(code: code, message: message, exit: .unavailable)
    }
    public static func failed(_ code: String, _ message: String) -> ControlFailure {
        ControlFailure(code: code, message: message, exit: .failed)
    }

    /// Key-store errors map onto the CLI contract in one place.
    public static func from(_ error: AccessKeyError) -> ControlFailure {
        switch error {
        case .invalidName, .noScopes, .expiryInPast: return .usage(error.code, error.message)
        case .nameTaken, .tooManyKeys: return .refused(error.code, error.message)
        case .notFound: return .notFound(error.code, error.message)
        case .randomUnavailable, .storeUnavailable: return .failed(error.code, error.message)
        }
    }
}

/// What a router answers: a JSON object, optionally flagged partial, or a failure.
public enum ControlReply: @unchecked Sendable {
    case ok([String: Any], partial: Bool)
    case failure(ControlFailure)

    public static func ok(_ result: [String: Any]) -> ControlReply { .ok(result, partial: false) }
}

/// Implemented by the app (and by test hosts). Called off the main thread; an
/// implementation that touches app state hops to the main actor itself.
public protocol ControlRouter: AnyObject, Sendable {
    func handle(command: String, args: [String: Any]) async -> ControlReply
    /// Actor-hopping routers must gate dispatch on the destination actor,
    /// immediately before touching state, not before waiting for that actor.
    func handle(command: String, args: [String: Any], operation: ControlOperation) async -> ControlReply
}

public extension ControlRouter {
    func handle(command: String, args: [String: Any], operation: ControlOperation) async -> ControlReply {
        guard operation.beginDispatch() else { return .failure(ControlOperation.cancelled) }
        return await handle(command: command, args: args)
    }
}

/// Atomically arbitrates the timeout versus the start of app work. Task
/// cancellation alone cannot close the race between a check and a mutation.
public final class ControlOperation: @unchecked Sendable {
    private enum State { case queued, started, cancelled }
    private let lock = NSLock()
    private var state = State.queued

    public init() {}

    public func beginDispatch() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .queued, !Task.isCancelled else { return false }
        state = .started
        return true
    }

    /// True only when the request can still be prevented from running.
    public func cancelBeforeDispatch() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .queued else { return state == .cancelled }
        state = .cancelled
        return true
    }

    public static let cancelled = ControlFailure.unavailable(
        "app_not_responding", "visualizer did not answer in time. The queued command was cancelled before dispatch; no changes were made.")
    public static let outcomeUnknown = ControlFailure.unavailable(
        "app_not_responding", "visualizer did not answer in time; outcome unknown. The command may still finish. Check visualizer status and the affected state before taking further action; do not repeat a restore blindly.")
}

/// Wire encoding, shared by the server, the client and the tests.
public enum ControlWire {
    public struct Request: @unchecked Sendable {
        public let version: Int
        public let command: String
        public let args: [String: Any]

        public init(command: String, args: [String: Any], version: Int = ControlChannel.protocolVersion) {
            self.version = version
            self.command = command
            self.args = args
        }
    }

    public enum DecodeError: Error, Equatable {
        case tooLarge
        case notJSON
        case browserShaped
        case unsupportedVersion(Int)
        case missingCommand
    }

    /// Anything a browser or an HTTP client would send is refused before it is
    /// parsed: a request line, or an `Origin`/`Host` header anywhere.
    public static func looksLikeHTTP(_ data: Data) -> Bool {
        guard let text = String(data: data.prefix(8 * 1024), encoding: .utf8) ?? String(data: data.prefix(8 * 1024), encoding: .isoLatin1) else {
            return false
        }
        let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        if firstLine.range(of: #"^[A-Z]+ \S+ HTTP/"#, options: .regularExpression) != nil { return true }
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let lower = line.lowercased()
            if lower.hasPrefix("origin:") || lower.hasPrefix("host:") { return true }
        }
        return false
    }

    public enum EncodeError: Error, Equatable { case invalidArguments }

    /// The ONE way agent-cli code turns an object into JSON. On Darwin,
    /// `JSONSerialization.data` raises an Objective-C exception — which `try?`
    /// cannot catch — for NaN, infinity, a Date or any non-JSON value; one such
    /// value in a reply would otherwise take the whole app down.
    public static func jsonData(_ object: Any, pretty: Bool = false) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys])
    }

    public static func encode(_ request: Request) throws -> Data {
        let object: [String: Any] = ["v": request.version, "command": request.command, "args": request.args]
        guard var data = jsonData(object) else { throw EncodeError.invalidArguments }
        data.append(0x0a)
        return data
    }

    public static func decodeRequest(_ data: Data) -> Result<Request, DecodeError> {
        guard data.count <= ControlChannel.maximumRequestBytes else { return .failure(.tooLarge) }
        guard !looksLikeHTTP(data) else { return .failure(.browserShaped) }
        var body = data
        while let last = body.last, last == 0x0a || last == 0x0d { body.removeLast() }
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .failure(.notJSON)
        }
        let version = (object["v"] as? NSNumber)?.intValue ?? 0
        guard version == ControlChannel.protocolVersion else { return .failure(.unsupportedVersion(version)) }
        guard let command = object["command"] as? String, !command.isEmpty, command.utf8.count <= 64 else {
            return .failure(.missingCommand)
        }
        return .success(Request(command: command, args: object["args"] as? [String: Any] ?? [:], version: version))
    }

    public static func encode(_ reply: ControlReply) -> Data {
        var object: [String: Any] = ["v": ControlChannel.protocolVersion]
        switch reply {
        case .ok(let result, let partial):
            object["ok"] = true
            object["result"] = result
            if partial { object["partial"] = true }
        case .failure(let failure):
            object["ok"] = false
            var error: [String: Any] = ["code": failure.code, "message": failure.message, "exit": Int(failure.exit.rawValue)]
            if !failure.detail.isEmpty { error["detail"] = failure.detail }
            object["error"] = error
        }
        if let data = jsonData(object), data.count <= ControlChannel.maximumResponseBytes { return data }
        return Data(#"{"error":{"code":"unencodable_result","exit":1,"message":"The app produced an answer that could not be encoded."},"ok":false,"v":1}"#.utf8)
    }

    public static func decodeReply(_ data: Data) -> ControlReply? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ok = object["ok"] as? Bool else { return nil }
        if ok {
            return .ok(object["result"] as? [String: Any] ?? [:], partial: object["partial"] as? Bool ?? false)
        }
        guard let error = object["error"] as? [String: Any], let code = error["code"] as? String else { return nil }
        let exit = VisualizerExit(rawValue: Int32((error["exit"] as? NSNumber)?.intValue ?? 1)) ?? .failed
        return .failure(ControlFailure(code: code, message: error["message"] as? String ?? code, exit: exit,
                                       detail: error["detail"] as? [String: String] ?? [:]))
    }
}

/// Dates on the wire: ISO-8601 UTC, seconds precision.
public enum ControlTime {
    public static func string(_ date: Date?) -> Any {
        guard let date else { return NSNull() }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
