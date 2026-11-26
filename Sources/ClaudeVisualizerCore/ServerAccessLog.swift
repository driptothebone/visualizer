#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Metadata only. Callers never pass request text, headers, URLs or bodies.
public struct ServerAccessEvent: Codable, Equatable {
    public let time: Date
    public let listener: String
    public let networkKind: String
    public let client: String
    public let route: String
    public let status: Int
    public var count: Int
    /// The NAME of the access key the request used or tried (agent-cli). A
    /// name the owner chose — never the key itself. Absent in events written
    /// before keys existed, and when no known key was presented.
    public let key: String?
    /// How the credential was judged: an `AccessKeyOutcome` raw value
    /// (`same_mac`, `keyless`, `key`, `session`, `missing`, `wrong`, `expired`, `revoked`,
    /// `wrong_scope`). Absent in older events and for requests refused before
    /// any credential was looked at.
    public let auth: String?

    /// The typed outcome, when `auth` holds a known one.
    public var outcome: AccessKeyOutcome? { auth.flatMap(AccessKeyOutcome.init(rawValue:)) }

    fileprivate init(time: Date, listener: String, networkKind: String, client: String, route: String, status: Int,
                     key: String?, auth: AccessKeyOutcome?) {
        self.time = time
        self.listener = listener
        self.networkKind = networkKind
        self.client = client
        self.route = route
        self.status = status
        self.count = 1
        self.key = key
        self.auth = auth?.rawValue
    }
}

/// A single bounded ring shared by all listeners. Disk writes are delayed and
/// coalesced; read/clear never wait for a socket or a timer. Failure to persist
/// cannot break a response. Only fixed labels and numeric IP literals survive.
public final class ServerAccessLog {
    public static let shared = ServerAccessLog(url: VisualizerPaths.file("access-log/events.json"))
    public static let capacity = 500
    private let url: URL
    private let queue = DispatchQueue(label: "visualizer.server-access-log")
    private var events: [ServerAccessEvent] = []
    private var pending = false
    private var revision: UInt64 = 0

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url), data.count <= 256_000,
           let loaded = try? JSONDecoder().decode([ServerAccessEvent].self, from: data) {
            // Events written before keys existed carry neither `key` nor
            // `auth` and load as they are; a present field must be one this
            // build could have written, or the event is dropped. Events of
            // the retired read-only agent API (`api`, #192) are dropped too.
            events = Array(loaded.suffix(Self.capacity)).filter {
                ["dashboard", "peer"].contains($0.listener) &&
                ["loopback", "lan", "tailscale"].contains($0.networkKind) &&
                Self.numericIP($0.client) != nil &&
                ["page", "state_or_report", "asset", "login", "other", "request", "refused"].contains($0.route) &&
                (100...599).contains($0.status) && (1...1_000_000).contains($0.count) &&
                ($0.key.map(AccessKeyStore.isValidName) ?? true) &&
                ($0.auth == nil || $0.outcome != nil)
            }
        }
    }

    /// One request's metadata. Use a fixed route class, not its path. `key`
    /// is the NAME of the key that was used or tried; anything that is not a
    /// valid key name is dropped rather than stored, so a secret passed here
    /// by mistake never reaches the log.
    public func record(listener: String, client: String?, route: String, status: Int,
                       key: String? = nil, auth: AccessKeyOutcome? = nil, now: Date = Date()) {
        guard ["dashboard", "peer"].contains(listener),
              ["page", "state_or_report", "asset", "login", "other", "request", "refused"].contains(route),
              (100...599).contains(status), let client, let ip = Self.numericIP(client),
              let kind = DashboardNetworkScope.classify(ip) else { return }
        let name = key.flatMap { AccessKeyStore.isValidName($0) ? $0 : nil }
        let outcome = auth?.rawValue
        queue.async { [self] in
            // Polls from one route may interleave with other routes. Keep one
            // row per matching client/route/status/key/outcome in a 60-second
            // window, so "phone allowed" and "wrong key" never merge.
            if let index = events.lastIndex(where: {
                $0.listener == listener && $0.client == ip && $0.route == route &&
                $0.status == status && $0.key == name && $0.auth == outcome &&
                now.timeIntervalSince($0.time) >= 0 && now.timeIntervalSince($0.time) < 60
            }) {
                events[index].count = min(1_000_000, events[index].count + 1)
            } else {
                events.append(ServerAccessEvent(time: now, listener: listener, networkKind: kind.rawValue,
                                               client: ip, route: route, status: status, key: name, auth: auth))
                if events.count > Self.capacity { events.removeFirst(events.count - Self.capacity) }
            }
            scheduleWrite()
        }
    }

    public func recent() -> [ServerAccessEvent] { queue.sync { Array(events.reversed()) } }

    public func clear() {
        queue.sync {
            events.removeAll()
            revision &+= 1
            pending = false
            persist()
        }
    }

    /// For tests or orderly shutdown; normal requests do not force disk I/O.
    public func flush() { queue.sync { persist() } }

    private func scheduleWrite() {
        guard !pending else { return }
        pending = true
        let scheduled = revision
        queue.asyncAfter(deadline: .now() + 15) { [self] in
            guard revision == scheduled else { return }
            pending = false
            persist()
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(events) else { return }
        let parent = url.deletingLastPathComponent()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            // Refuse a symlink or a shared directory. A private file must not
            // transit through a world-readable temporary inode.
            var folder = stat()
            guard lstat(parent.path, &folder) == 0,
                  folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == geteuid(),
                  folder.st_mode & mode_t(0o077) == 0 else { return }
            let temporary = parent.appendingPathComponent(".server-access-\(UUID().uuidString)")
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return }
            defer { unlink(temporary.path) }
            let written = data.withUnsafeBytes { bytes -> Bool in
                guard var pointer = bytes.baseAddress else { return false }
                var remaining = bytes.count
                while remaining > 0 {
                    let count = Darwin.write(fd, pointer, remaining)
                    guard count > 0 else { return false }
                    pointer += count
                    remaining -= count
                }
                return true
            }
            let closed = close(fd)
            guard written, closed == 0 else { return }
            var target = stat()
            guard lstat(url.path, &target) != 0 ||
                  (target.st_mode & S_IFMT == S_IFREG && target.st_uid == geteuid()) else { return }
            _ = rename(temporary.path, url.path)
        } catch { /* Logging cannot affect the network service. */ }
    }

    private static func numericIP(_ input: String) -> String? {
        guard !input.contains("%"), input.count <= 45 else { return nil }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if input.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            guard inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        } else if input.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            guard inet_ntop(AF_INET6, &ipv6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        } else { return nil }
        return String(cString: buffer)
    }
}

/// Per-client failed-login throttling, independent of the successful session.
/// No token material enters this state. Capped storage and expiry keep it bounded.
///
/// A client is its FULL address, IPv4 or IPv6. Counting IPv6 by /64 was wrong
/// for the networks the dashboard serves: every Tailscale device sits in one
/// shared prefix (`fd7a:115c:a1e0::/48`, handed out by the coordinator, so a
/// device cannot rotate its address), and a home LAN with ULA addresses gives
/// all its devices one /64. Counting by prefix let one device with a stale key
/// lock every phone out, and let any client that signed in clear an
/// attacker's count. A success clears only its own address.
///
/// A guess is RESERVED before its key is judged (`begin`) and then ends as
/// `failed`, `succeeded` or `abandoned` (nothing was tested). A reserved guess
/// counts as a failure until it ends, so guesses sent in parallel cannot all
/// be judged before the lockout applies: no more run than the schedule lets
/// through one after another, and after a lockout only one at a time.
///
/// Rotating IPv6 addresses (wave 4). A device on a home network can give
/// itself any number of addresses inside its /64, and each new address would
/// get its own five guesses, so guessing was unlimited. For IPv6 outside
/// Tailscale (whose addresses the coordinator hands out, so a device cannot
/// rotate them) the /64 is watched as well as the address:
///
/// * each address in the /64 counts its recent failures, at most the five
///   that hold it off; once the /64 adds up to `subnetLockouts` addresses'
///   worth (four addresses held off, or the same number of guesses spread
///   over more addresses, one or two each), EVERY address in that /64 is
///   held off too — the first time for 30 seconds, as long as the addresses
///   themselves, then twice as long each time it trips again, at most 15
///   minutes;
/// * after it tripped, the /64 gets one guess at a time, and every further
///   failure trips it again;
/// * one stale Pi (or three) never trips it, so a phone next to it is never
///   locked out by it; a success clears only its own address, never the /64
///   hold; and the /64 forgets after 30 quiet minutes.
///
/// IPv4 (also written in IPv6 form) and Tailscale count by address only.
public final class DashboardLoginBackoff {
    private struct Attempt {
        var failures: Int; var until: Date; var lastSeen: Date; var pending: Int
        /// The /64 this address belongs to, when its /64 is watched.
        var subnet: String?
    }
    /// One watched /64: how often it tripped, and until when it is held off.
    private struct SubnetHold { var holds: Int; var until: Date; var lastSeen: Date }
    private let lock = NSLock()
    private var attempts: [String: Attempt] = [:]
    private var subnets: [String: SubnetHold] = [:]
    public init() {}

    /// How many addresses' worth of failures (five each) one /64 may add up
    /// to before the whole /64 is held off.
    public static let subnetLockouts = 4
    private static let failuresPerLockout = 5
    private static var subnetThreshold: Int { subnetLockouts * failuresPerLockout }
    /// How long a /64 remembers its addresses' failures and its holds.
    private static let subnetMemory: TimeInterval = 1800

    /// The delay after `failures` failures: none for the first four, then 30
    /// seconds, doubling, at most 15 minutes.
    static func delay(after failures: Int) -> Int {
        failures < 5 ? 0 : min(900, 30 * (1 << min(10, failures - 5)))
    }

    /// The /64 a client's guesses are also counted in, or nil when the
    /// client counts by its address alone: IPv4 (also written in IPv6 form),
    /// a Tailscale address (`fd7a:115c:a1e0::/48`), anything that is not an
    /// address.
    public static func subnetKey(_ client: String) -> String? {
        var ipv6 = in6_addr()
        guard !client.contains("%"), client.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff { return nil }
        if Array(bytes[0..<6]) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return nil }
        let groups = stride(from: 0, to: 8, by: 2).map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
        return groups.joined(separator: ":") + "::/64"
    }

    /// The throttle's name for a client: its full address in one canonical
    /// spelling, so `fd00::1` and `fd00:0:0::1` are one client. An IPv4
    /// address written in IPv6 form counts as itself. Anything else is used
    /// as given.
    public static func clientKey(_ client: String) -> String {
        var ipv6 = in6_addr()
        guard !client.contains("%"), client.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else { return client }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return bytes[12..<16].map(String.init).joined(separator: ".")
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &ipv6, &buffer, socklen_t(buffer.count)) != nil else { return client }
        return String(cString: buffer)
    }

    /// Whether a new guess from this client would be let through now.
    public func allowed(_ client: String, at now: Date = Date()) -> Bool {
        let key = Self.clientKey(client)
        let subnet = Self.subnetKey(client)
        lock.lock(); defer { lock.unlock() }
        return Self.admits(attempts[key], at: now) && subnetAdmits(subnet, at: now)
    }

    private static func admits(_ attempt: Attempt?, at now: Date) -> Bool {
        guard let attempt else { return true }
        guard attempt.until <= now else { return false }
        // Every guess still being judged counts as if it fails.
        return attempt.pending == 0 || delay(after: attempt.failures + attempt.pending) == 0
    }

    /// How much one /64 was guessed at lately: each address's failures, at
    /// most the five that hold it off — settled, and counting the guesses
    /// still being judged as failures — and how many are being judged.
    private func subnetScore(_ subnet: String, at now: Date) -> (settled: Int, withPending: Int, pending: Int) {
        var settled = 0, withPending = 0, pending = 0
        for attempt in attempts.values
        where attempt.subnet == subnet && now.timeIntervalSince(attempt.lastSeen) < Self.subnetMemory {
            settled += min(attempt.failures, Self.failuresPerLockout)
            withPending += min(attempt.failures + attempt.pending, Self.failuresPerLockout)
            pending += attempt.pending
        }
        return (settled, withPending, pending)
    }

    /// Whether the client's /64 lets a new guess through (always true for a
    /// client counted by its address alone).
    private func subnetAdmits(_ subnet: String?, at now: Date) -> Bool {
        guard let subnet else { return true }
        if let hold = subnets[subnet], hold.until > now { return false }
        let score = subnetScore(subnet, at: now)
        // A /64 that tripped gets one guess at a time.
        if score.settled >= Self.subnetThreshold { return score.pending == 0 }
        // Guesses still being judged count as if they fail, so guesses sent in
        // parallel from many addresses cannot all be judged before it trips.
        return score.withPending < Self.subnetThreshold
    }

    /// After a failure: trips the /64 once its addresses add up to the
    /// threshold. Each trip holds the whole /64 off twice as long as the one
    /// before (30 seconds first, at most 15 minutes).
    private func noteSubnetFailure(_ subnet: String, at now: Date) {
        guard subnetScore(subnet, at: now).settled >= Self.subnetThreshold else { return }
        var hold = subnets[subnet] ?? SubnetHold(holds: 0, until: .distantPast, lastSeen: now)
        if hold.until <= now && now.timeIntervalSince(hold.lastSeen) >= Self.subnetMemory { hold.holds = 0 }
        hold.holds = min(20, hold.holds + 1)
        let delay = Self.delay(after: Self.failuresPerLockout - 1 + hold.holds)
        hold.until = max(hold.until, now.addingTimeInterval(Double(delay)))
        hold.lastSeen = now
        subnets[subnet] = hold
    }

    /// Reserves one guess before its key is judged. False: the client (or
    /// its /64) is held off, and nothing may be judged. Every true must be
    /// ended by exactly one of `failed`, `succeeded` or `abandoned`.
    public func begin(_ client: String, at now: Date = Date()) -> Bool {
        let key = Self.clientKey(client)
        let subnet = Self.subnetKey(client)
        lock.lock(); defer { lock.unlock() }
        guard Self.admits(attempts[key], at: now), subnetAdmits(subnet, at: now) else { return false }
        prune(at: now)
        var attempt = attempts[key]
            ?? Attempt(failures: 0, until: .distantPast, lastSeen: now, pending: 0, subnet: subnet)
        attempt.pending += 1
        attempt.lastSeen = now
        attempts[key] = attempt
        return true
    }

    /// Ends a guess as a failure. Returns the client's own refusal delay
    /// after this failure, or zero before the threshold (its /64 may be held
    /// off as well).
    @discardableResult public func failed(_ client: String, at now: Date = Date()) -> TimeInterval {
        let key = Self.clientKey(client)
        let subnet = Self.subnetKey(client)
        lock.lock(); defer { lock.unlock() }
        prune(at: now)
        var attempt = attempts[key]
            ?? Attempt(failures: 0, until: .distantPast, lastSeen: now, pending: 0, subnet: subnet)
        attempt.pending = max(0, attempt.pending - 1)
        attempt.failures = min(20, attempt.failures + 1)
        let delay = Self.delay(after: attempt.failures)
        attempt.until = max(attempt.until, now.addingTimeInterval(Double(delay)))
        attempt.lastSeen = now
        attempts[key] = attempt
        if let subnet { noteSubnetFailure(subnet, at: now) }
        return Double(delay)
    }

    /// Ends a guess that was right: the client's failures are forgotten —
    /// never its /64's hold, nor its neighbours' failures.
    public func succeeded(_ client: String) {
        let key = Self.clientKey(client)
        lock.lock(); defer { lock.unlock() }
        guard var attempt = attempts[key] else { return }
        attempt.pending = max(0, attempt.pending - 1)
        guard attempt.pending > 0 else { attempts.removeValue(forKey: key); return }
        attempt.failures = 0
        attempt.until = .distantPast
        attempts[key] = attempt
    }

    /// Ends a reserved guess that tested nothing (no key, a malformed form):
    /// it neither counts nor clears.
    public func abandoned(_ client: String) {
        let key = Self.clientKey(client)
        lock.lock(); defer { lock.unlock() }
        guard var attempt = attempts[key] else { return }
        attempt.pending = max(0, attempt.pending - 1)
        if attempt.pending == 0 && attempt.failures == 0 {
            attempts.removeValue(forKey: key)
        } else {
            attempts[key] = attempt
        }
    }

    /// Bounded memory: past 512 clients, idle ones (30 minutes) go first,
    /// then the oldest that has no guess being judged. The same for /64
    /// holds, never one that is holding off now.
    private func prune(at now: Date) {
        if attempts.count >= 512 {
            attempts = attempts.filter { $0.value.pending > 0 || now.timeIntervalSince($0.value.lastSeen) < 1800 }
            if attempts.count >= 512,
               let oldest = attempts.filter({ $0.value.pending == 0 }).min(by: { $0.value.lastSeen < $1.value.lastSeen }) {
                attempts.removeValue(forKey: oldest.key)
            }
        }
        if subnets.count >= 512 {
            subnets = subnets.filter { $0.value.until > now || now.timeIntervalSince($0.value.lastSeen) < Self.subnetMemory }
            if subnets.count >= 512,
               let oldest = subnets.filter({ $0.value.until <= now }).min(by: { $0.value.lastSeen < $1.value.lastSeen }) {
                subnets.removeValue(forKey: oldest.key)
            }
        }
    }
}
