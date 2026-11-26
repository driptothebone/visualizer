#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Atomic owner-only writes through a pinned, no-follow parent directory.
public enum SecureAtomicFileWriter {
    public static func ensurePrivateDirectory(at url: URL) throws {
        let directory = try SecureDirectory(url, create: true)
        guard fchmod(directory.descriptor, 0o700) == 0 else { throw POSIXError(.EPERM) }
    }
    public static func write(_ data: Data, to destination: URL, createPrivateParent: Bool = false) throws {
        let directory = try SecureDirectory(destination.deletingLastPathComponent(), create: createPrivateParent)
        try directory.write(data, name: destination.lastPathComponent)
    }
}
