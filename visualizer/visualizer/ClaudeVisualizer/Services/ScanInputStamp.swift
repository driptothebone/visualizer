import Foundation
import Darwin

/// Cheap metadata only. Never opens an input or resolves symlinks on a hit.
/// A failed stat is not an unchanged source; absence is a distinct input.
final class ScanInvalidation: @unchecked Sendable {
    private let lock = NSLock()
    private var dirty = true
    var isDirty: Bool { lock.lock(); defer { lock.unlock() }; return dirty }
    func clear() { lock.lock(); dirty = false; lock.unlock() }
    func markDirty() { lock.lock(); dirty = true; lock.unlock() }
}

enum ScanInputStamp {
    static func file(_ url: URL) -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? "missing" : nil
        }
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

}
