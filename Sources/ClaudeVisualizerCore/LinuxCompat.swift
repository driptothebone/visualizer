// Linux stand-ins for the Apple-only APIs ClaudeVisualizerCore uses, so the
// shared core builds for the headless Linux collector
// (docs/LINUX-COLLECTOR-PLAN.md, P1).
//
// The whole file is `#if os(Linux)`: on macOS it compiles to nothing and every
// call site keeps resolving to the system API it always used. Each stand-in
// keeps the Apple name and signature its call sites already use, and the
// Apple meaning: where Linux cannot provide that meaning, the stand-in fails
// closed (an error or nil), never a guessed success.
#if os(Linux)
import CZlib
import Foundation
import Glibc

// MARK: - `Darwin.`-qualified calls

/// Call sites write `Darwin.close(fd)` (and friends) to step past a method of
/// the same name. There is no Darwin module on Linux, so this namespace
/// forwards those exact calls to Glibc.
enum Darwin {
    @discardableResult
    static func close(_ descriptor: Int32) -> Int32 { Glibc.close(descriptor) }

    @discardableResult
    static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        Glibc.read(descriptor, buffer, count)
    }

    @discardableResult
    static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
        Glibc.write(descriptor, buffer, count)
    }

    /// `MSG_NOSIGNAL` is Linux's per-call form of the `SO_NOSIGPIPE` the Mac
    /// sets on the socket: a closed peer is an error, not a signal.
    @discardableResult
    static func send(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ flags: Int32) -> Int {
        Glibc.send(descriptor, buffer, count, flags | Int32(MSG_NOSIGNAL))
    }

    @discardableResult
    static func bind(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Int32 {
        Glibc.bind(descriptor, address, length)
    }

    @discardableResult
    static func connect(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Int32 {
        Glibc.connect(descriptor, address, length)
    }

    @discardableResult
    static func listen(_ descriptor: Int32, _ backlog: Int32) -> Int32 { Glibc.listen(descriptor, backlog) }

    @discardableResult
    static func accept(_ descriptor: Int32, _ address: UnsafeMutablePointer<sockaddr>?,
                       _ length: UnsafeMutablePointer<socklen_t>?) -> Int32 {
        Glibc.accept(descriptor, address, length)
    }

    @discardableResult
    static func poll(_ descriptors: UnsafeMutablePointer<pollfd>?, _ count: nfds_t, _ timeout: Int32) -> Int32 {
        Glibc.poll(descriptors, count, timeout)
    }
}

// MARK: - Socket and file constants with Apple's types

/// Glibc imports these as an enum and as `Int`; Apple's are `Int32`, which is
/// what `socket(2)` and `setsockopt(2)` take. Module-level, so they shadow the
/// Glibc spelling inside this module only.
let SOCK_STREAM = Int32(Glibc.SOCK_STREAM.rawValue)
let IPPROTO_IPV6 = Int32(Glibc.IPPROTO_IPV6)
let SHUT_RDWR = Int32(Glibc.SHUT_RDWR)

/// Apple's per-socket "no SIGPIPE" option. Linux has none, so this is a
/// sentinel no Linux option uses, and `setsockopt` below turns it into the
/// Linux equivalent: SIGPIPE ignored for the process, so a write to a closed
/// peer is EPIPE, never process death. The call sites stay as on the Mac.
let SO_NOSIGPIPE: Int32 = -0x4E53

/// Forwards to Glibc unchanged for every real option (module-level, so it
/// shadows Glibc's only inside this module).
@discardableResult
func setsockopt(_ descriptor: Int32, _ level: Int32, _ option: Int32,
                _ value: UnsafeRawPointer?, _ length: socklen_t) -> Int32 {
    if level == SOL_SOCKET && option == SO_NOSIGPIPE {
        LinuxCompat.ignoreBrokenPipeSignal()
        return 0
    }
    return Glibc.setsockopt(descriptor, level, option, value, length)
}

enum LinuxCompat {
    /// Linux has no `SO_NOSIGPIPE`/`F_SETNOSIGPIPE`. Where the Mac sets one,
    /// Linux ignores SIGPIPE for the process instead (once), so a write to a
    /// closed peer or a dead child's pipe is EPIPE, never process death.
    static func ignoreBrokenPipeSignal() {
        _ = brokenPipeIgnored
    }

    private static let brokenPipeIgnored: Bool = {
        signal(SIGPIPE, SIG_IGN)
        return true
    }()

    /// Apple's IOPlatformUUID stand-in: systemd's per-machine ID. Callers
    /// only ever use it hashed (`machine-id(5)` asks for exactly that).
    static func machineIdentifier() -> String? {
        guard let data = FileManager.default.contents(atPath: "/etc/machine-id"), data.count <= 256 else { return nil }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count == 32, value.allSatisfy({ $0.isHexDigit }) else { return nil }
        return value
    }

    /// Restricts a socket to one interface (Apple: `IP_BOUND_IF` with an index;
    /// Linux: `SO_BINDTODEVICE` with the name). Fails closed: a refusal (for
    /// example without the privilege the kernel wants) is returned, never
    /// skipped.
    static func bindToInterface(_ descriptor: Int32, name: String) -> Int32 {
        var bytes = Array(name.utf8CString)
        return setsockopt(descriptor, SOL_SOCKET, SO_BINDTODEVICE, &bytes, socklen_t(bytes.count))
    }
}

// MARK: - BSD `sockaddr` length fields

// Linux socket addresses carry no length byte; the length is the struct's own
// size, passed separately. Writes are dropped; reads return that size.
extension sockaddr_in {
    var sin_len: UInt8 {
        get { UInt8(MemoryLayout<sockaddr_in>.size) }
        set {}
    }
}

extension sockaddr_in6 {
    var sin6_len: UInt8 {
        get { UInt8(MemoryLayout<sockaddr_in6>.size) }
        set {}
    }
}

extension sockaddr_un {
    var sun_len: UInt8 {
        get { UInt8(MemoryLayout<sockaddr_un>.size) }
        set {}
    }
}

extension sockaddr {
    /// The size for the address's family; non-IP families (Linux lists
    /// `AF_PACKET` interfaces too) get the generic size, which `getnameinfo`
    /// refuses, exactly as the Mac skips its non-IP entries.
    var sa_len: UInt8 {
        switch Int32(sa_family) {
        case AF_INET: return UInt8(MemoryLayout<sockaddr_in>.size)
        case AF_INET6: return UInt8(MemoryLayout<sockaddr_in6>.size)
        default: return UInt8(MemoryLayout<sockaddr>.size)
        }
    }
}

// MARK: - `stat` timestamps

extension stat {
    var st_mtimespec: timespec { st_mtim }
    var st_ctimespec: timespec { st_ctim }
}

// MARK: - Peer credentials of a Unix socket

/// `struct ucred` (needs `_GNU_SOURCE`, so Glibc does not export it).
private struct LinuxPeerCredentials {
    var pid: pid_t = 0
    var uid: uid_t = 0
    var gid: gid_t = 0
}

/// BSD `getpeereid` over Linux `SO_PEERCRED`: the IDs the connecting process
/// had when it called `connect(2)`, as on macOS.
func getpeereid(_ descriptor: Int32, _ uid: UnsafeMutablePointer<uid_t>, _ gid: UnsafeMutablePointer<gid_t>) -> Int32 {
    var credentials = LinuxPeerCredentials()
    var length = socklen_t(MemoryLayout<LinuxPeerCredentials>.size)
    guard getsockopt(descriptor, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0,
          length == socklen_t(MemoryLayout<LinuxPeerCredentials>.size) else { return -1 }
    uid.pointee = credentials.uid
    gid.pointee = credentials.gid
    return 0
}

// MARK: - Executable path

/// `_NSGetExecutablePath` over `/proc/self/exe`, with Apple's contract: a nil
/// or short buffer gets the needed size back and -1.
func _NSGetExecutablePath(_ buffer: UnsafeMutablePointer<CChar>?, _ size: UnsafeMutablePointer<UInt32>) -> Int32 {
    var path = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    let count = readlink("/proc/self/exe", &path, Int(PATH_MAX))
    guard count > 0 else { return -1 }
    let needed = UInt32(count + 1)
    guard let buffer, size.pointee >= needed else {
        size.pointee = needed
        return -1
    }
    path.withUnsafeBufferPointer { source in
        buffer.update(from: source.baseAddress!, count: count)
    }
    buffer[count] = 0
    return 0
}

// MARK: - Hidden terminal prompt

let RPP_REQUIRE_TTY: Int32 = 0x02

/// The signal that interrupted the hidden prompt (0: none). Written by the
/// signal handler, read by the prompt loop. A plain word: the handler only
/// stores a small integer, as `readpassphrase(3)` itself does.
nonisolated(unsafe) private var promptSignal: Int32 = 0

/// `struct sigaction` (named apart from the `sigaction` function).
private typealias SignalAction = sigaction

/// The signals `readpassphrase(3)` intercepts so an interrupted prompt can
/// put the terminal back before the signal takes its usual effect.
private let promptSignals: [Int32] = [SIGALRM, SIGHUP, SIGINT, SIGPIPE, SIGQUIT, SIGTERM]

/// `readpassphrase(3)` for the one way Core calls it (`RPP_REQUIRE_TTY`):
/// prompt on `/dev/tty` with echo off, read one line, restore the terminal.
/// No terminal means nil, never a read from standard input.
///
/// Like Apple's, an interrupting signal (Ctrl-C, hang-up, terminate, ...)
/// first restores the terminal, then the signal's previous disposition is put
/// back and the signal is re-sent to this process: the default action still
/// ends the program, a handler the program installed still runs, an ignored
/// signal still returns nil (no secret was read).
func readpassphrase(_ prompt: String, _ buffer: UnsafeMutablePointer<CChar>, _ size: Int,
                    _ flags: Int32) -> UnsafeMutablePointer<CChar>? {
    guard size > 1 else { return nil }
    let tty = open("/dev/tty", O_RDWR | O_CLOEXEC | O_NOCTTY)
    guard tty >= 0 else { return nil }
    defer { Glibc.close(tty) }
    var original = termios()
    guard tcgetattr(tty, &original) == 0 else { return nil }

    // Catch the signals before echo goes off, so there is no window in which
    // the terminal is silent and a signal can leave it so. The wait is a
    // short `poll`, so a signal that lands just before the wait is still seen
    // on the next turn of the loop.
    promptSignal = 0
    var handler = SignalAction()
    handler.__sigaction_handler.sa_handler = { signal in promptSignal = signal }
    sigemptyset(&handler.sa_mask)
    handler.sa_flags = 0
    var previous = [Int32: SignalAction]()
    for signal in promptSignals {
        var old = SignalAction()
        if sigaction(signal, &handler, &old) == 0 { previous[signal] = old }
    }

    var silent = original
    silent.c_lflag &= ~tcflag_t(ECHO)
    var line: UnsafeMutablePointer<CChar>?
    if tcsetattr(tty, TCSAFLUSH, &silent) == 0 {
        _ = prompt.withCString { Glibc.write(tty, $0, strlen($0)) }
        var length = 0
        var byte: UInt8 = 0
        while promptSignal == 0 {
            var wait = pollfd(fd: tty, events: Int16(POLLIN), revents: 0)
            if poll(&wait, 1, 50) <= 0 { continue }  // timeout or EINTR: re-check the flag
            let count = Glibc.read(tty, &byte, 1)
            if count < 0 && errno == EINTR { continue }
            guard count == 1 else {
                if length > 0 { buffer[length] = 0; line = buffer }
                break
            }
            if byte == 0x0A || byte == 0x0D {
                buffer[length] = 0
                line = buffer
                break
            }
            if length < size - 1 {
                buffer[length] = CChar(bitPattern: byte)
                length += 1
            }
        }
        _ = tcsetattr(tty, TCSAFLUSH, &original)
        _ = Glibc.write(tty, "\n", 1)
    }

    for (signal, old) in previous {
        var restore = old
        _ = sigaction(signal, &restore, nil)
    }
    let interrupted = promptSignal
    promptSignal = 0
    if interrupted != 0 {
        // Nothing typed so far is returned from an interrupted prompt.
        for index in 0..<size { buffer[index] = 0 }
        _ = raise(interrupted)
        return nil
    }
    return line
}

// MARK: - Security: random bytes

typealias SecRandomRef = OpaquePointer
let kSecRandomDefault: SecRandomRef? = nil
let errSecSuccess: Int32 = 0

/// `SecRandomCopyBytes` over the system CSPRNG (`getrandom(2)`, through the
/// standard library's `SystemRandomNumberGenerator`).
func SecRandomCopyBytes(_ generator: SecRandomRef?, _ count: Int, _ bytes: UnsafeMutableRawPointer) -> Int32 {
    var random = SystemRandomNumberGenerator()
    var offset = 0
    while offset < count {
        var word = random.next()
        let take = min(MemoryLayout<UInt64>.size, count - offset)
        withUnsafeBytes(of: &word) { source in
            (bytes + offset).copyMemory(from: source.baseAddress!, byteCount: take)
        }
        offset += take
    }
    return errSecSuccess
}

// MARK: - Objective-C runtime

/// No autorelease pool exists without the Objective-C runtime; the body runs as is.
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result {
    try body()
}

// MARK: - CoreFoundation Bool/Number checks

// Core asks CF one question: is this JSON value a Boolean rather than a
// number? swift-corelibs-foundation answers it with the class of the box.
typealias CFTypeID = UInt
typealias CFTypeRef = AnyObject

private let booleanBoxClass = ObjectIdentifier(type(of: NSNumber(value: true)))
private let booleanTypeID: CFTypeID = 21
private let otherTypeID: CFTypeID = 22

func CFBooleanGetTypeID() -> CFTypeID { booleanTypeID }

func CFGetTypeID(_ object: CFTypeRef?) -> CFTypeID {
    guard let object else { return otherTypeID }
    return ObjectIdentifier(type(of: object)) == booleanBoxClass ? booleanTypeID : otherTypeID
}

func CFNumberIsFloatType(_ number: NSNumber) -> Bool {
    let type = String(cString: number.objCType)
    return type == "d" || type == "f"
}

// MARK: - Localization

extension String {
    /// The key form of a localized literal. Core only localizes plain keys
    /// (no interpolation), which is all this carries.
    struct LocalizationValue: ExpressibleByStringLiteral, Sendable {
        let key: String
        init(_ key: String) { self.key = key }
        init(stringLiteral value: String) { key = value }
    }

    init(localized value: LocalizationValue, bundle: Bundle? = nil) {
        self = (bundle ?? .main).localizedString(forKey: value.key, value: nil, table: nil)
    }
}

// MARK: - Foundation gaps

extension FileManager {
    /// No App Group containers on Linux: the widget snapshot has nowhere shared to go.
    func containerURL(forSecurityApplicationGroupIdentifier groupIdentifier: String) -> URL? { nil }
}

extension JSONSerialization.ReadingOptions {
    /// swift-corelibs-foundation has no JSON5 reader. Strict JSON still
    /// parses; a file that needs JSON5 does not, and stays unknown.
    static let json5Allowed: JSONSerialization.ReadingOptions = []
}

// MARK: - Raw zlib (Apple's Compression `COMPRESSION_ZLIB` / NSData `.zlib`)

/// Apple's "zlib" is raw DEFLATE (RFC 1951) with no zlib header or checksum,
/// which is zlib's negative-window-bits mode. Same bytes on the wire for any
/// conforming inflater; deflated bytes need not match Apple's encoder.
enum LinuxZlib {
    enum Failure: Error, Equatable {
        case setup
        case tooLarge
        case truncated
        case corrupt
    }

    private static let rawWindowBits: Int32 = -15

    static func deflateRaw(_ input: Data) throws -> Data {
        guard input.count <= Int(UInt32.max) else { throw Failure.tooLarge }
        var stream = z_stream()
        // Level 5 is what Apple's encoder documents for COMPRESSION_ZLIB.
        guard deflateInit2_(&stream, 5, Z_DEFLATED, rawWindowBits, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Failure.setup }
        defer { deflateEnd(&stream) }
        let bound = Int(deflateBound(&stream, uLong(input.count)))
        var output = Data(count: bound)
        let status: Int32 = input.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            output.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = target.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(target.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { throw Failure.corrupt }
        output.count = Int(stream.total_out)
        return output
    }

    /// Inflates under a hard output bound: stops the moment the output would
    /// pass `limit`.
    static func inflateRaw(_ input: Data, limit: Int) throws -> Data {
        guard !input.isEmpty else { throw Failure.truncated }
        guard input.count <= Int(UInt32.max) else { throw Failure.tooLarge }
        var stream = z_stream()
        guard inflateInit2_(&stream, rawWindowBits, ZLIB_VERSION,
                            Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Failure.setup }
        defer { inflateEnd(&stream) }
        let bufferSize = 256 * 1024
        let buffer = UnsafeMutablePointer<Bytef>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        var output = Data()
        try input.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(source.count)
            while true {
                stream.next_out = buffer
                stream.avail_out = uInt(bufferSize)
                let status = inflate(&stream, Z_NO_FLUSH)
                let produced = bufferSize - Int(stream.avail_out)
                if produced > 0 {
                    guard output.count + produced <= limit else { throw Failure.tooLarge }
                    output.append(buffer, count: produced)
                }
                switch status {
                case Z_STREAM_END:
                    return
                case Z_OK, Z_BUF_ERROR:
                    // No progress with no input left means a truncated stream.
                    if produced == 0 && stream.avail_in == 0 { throw Failure.truncated }
                    if produced == 0 && status == Z_BUF_ERROR { throw Failure.truncated }
                default:
                    throw Failure.corrupt
                }
            }
        }
        return output
    }
}

extension NSData {
    /// The one algorithm Core uses.
    enum CompressionAlgorithm {
        case zlib
    }

    func compressed(using algorithm: CompressionAlgorithm) throws -> NSData {
        try LinuxZlib.deflateRaw(Data(referencing: self)) as NSData
    }
}
#endif
