#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// One monotonic budget, captured at accept and shared by every read and write.
public struct ConnectionDeadline: Sendable {
    private let end: UInt64
    public init(seconds: TimeInterval, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        end = now + UInt64(max(0, seconds) * 1_000_000_000)
    }
    public func remaining(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> TimeInterval {
        now < end ? Double(end - now) / 1_000_000_000 : 0
    }
    public func prepare(_ descriptor: Int32, writing: Bool = false) -> Bool {
        let left = remaining()
        guard left > 0 else { return false }
        var timeout = timeval(tv_sec: Int(left), tv_usec: .init(max(1, (left - floor(left)) * 1_000_000)))
        return setsockopt(descriptor, SOL_SOCKET, writing ? SO_SNDTIMEO : SO_RCVTIMEO,
                          &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
    }
}

/// Closes the I/O window even while a synchronous handler is computing. The
/// lock prevents a late timer from shutting down a recycled descriptor.
public final class ConnectionDeadlineGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?
    private let timer: DispatchSourceTimer
    public init(descriptor: Int32, deadline: ConnectionDeadline) {
        self.descriptor = descriptor
        timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + deadline.remaining())
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            if let descriptor = self.descriptor { _ = shutdown(descriptor, SHUT_RDWR) }
        }
        timer.resume()
    }
    public func cancel() {
        lock.lock(); descriptor = nil; lock.unlock()
        timer.cancel()
    }
    deinit { cancel() }
}
