#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The listening descriptors of one keyed listener (the web dashboard or the
/// Other Mac listener), one per literal address, each watched by a read
/// source on the listener's accept queue.
///
/// Closing one waits until its descriptor really is closed. A read source's
/// cancel handler closes the descriptor, and libdispatch runs it some time
/// after `cancel()`: an empty `acceptQueue.sync {}` queued after the cancel
/// can run first. The listeners used to treat that as "closed", so switching
/// one off and on again, or revoking the last key and creating a new one,
/// could bind again while the old socket still listened on the very same
/// address — and the bind reported the port "in use by another program".
/// Now every source signals its own group from its cancel handler, after the
/// close, and closing waits for exactly those groups.
///
/// Used only on the listener's owner queue, like the table it replaces.
final class ListenerDescriptors {
    private struct Entry {
        let source: DispatchSourceRead
        /// Left by the cancel handler once the descriptor is closed.
        let closed: DispatchGroup
    }

    private let queue: DispatchQueue
    private var entries: [String: Entry] = [:]

    /// - Parameter queue: the accept queue; read events and the closing
    ///   cancel handlers run there.
    init(queue: DispatchQueue) {
        self.queue = queue
    }

    var isEmpty: Bool { entries.isEmpty }

    /// The literal addresses listening now.
    var addresses: Set<String> { Set(entries.keys) }

    /// Watches `fd`, listening on `address`, from now on; `onReadable` runs
    /// on the accept queue when a connection waits. The descriptor is this
    /// table's from here on: `stop` closes it.
    func add(_ fd: Int32, address: String, onReadable: @escaping () -> Void) {
        let closed = DispatchGroup()
        closed.enter()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler(handler: onReadable)
        source.setCancelHandler {
            _ = close(fd)
            closed.leave()
        }
        entries[address] = Entry(source: source, closed: closed)
        source.resume()
    }

    /// Stops listening on `addresses` and returns once each descriptor is
    /// closed, so the next bind of the same address and port finds nothing
    /// of this listener's there. Never call it on the accept queue: the
    /// cancel handlers it waits for run there.
    func stop<S: Sequence>(_ addresses: S) where S.Element == String {
        let closing = addresses.compactMap { entries.removeValue(forKey: $0) }
        guard !closing.isEmpty else { return }
        dispatchPrecondition(condition: .notOnQueue(queue))
        for entry in closing { entry.source.cancel() }
        for entry in closing { entry.closed.wait() }
    }

    /// Stops listening everywhere; returns once every descriptor is closed.
    func stopAll() {
        stop(Array(entries.keys))
    }
}
