#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Pins every directory component with openat(O_NOFOLLOW). Only system-owned
/// ancestors and owner-owned private directories are accepted. /tmp and /var
/// are the two system aliases accepted on macOS; arbitrary symlinks are refused.
public final class SecureDirectory {
    public let descriptor: Int32
    public var url: URL { URL(fileURLWithPath: "/dev/fd/\(descriptor)", isDirectory: true) }
    public static func sqlitePath(_ url: URL) -> String {
        expandingSystemAliases(url)
    }

    /// Expand only the two macOS system aliases, leaving any other link
    /// visible to callers that refuse symbolic links.
    static func expandingSystemAliases(_ url: URL) -> String {
        let path = url.path
        #if canImport(Darwin)
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { return "/private" + path }
        #endif
        return path
    }
    /// macOS volume/inode route to this held directory. SQLite needs a pathname
    /// for WAL and journal siblings; /dev/fd cannot traverse a directory on macOS.
    /// This route stays on the same directory after its ordinary name is moved.
    public func sqlitePath(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw POSIXError(.EINVAL) }
        var held = stat()
        guard fstat(descriptor, &held) == 0 else { throw POSIXError(.EIO) }
        #if canImport(Darwin)
        let anchor = "/.vol/\(held.st_dev)/\(held.st_ino)"
        #else
        // Linux has no /.vol; the held descriptor's /proc link reaches the
        // same directory, also after its ordinary name is moved.
        let anchor = "/proc/self/fd/\(descriptor)"
        #endif
        var reached = stat()
        guard stat(anchor, &reached) == 0, reached.st_dev == held.st_dev,
              reached.st_ino == held.st_ino, reached.st_mode & S_IFMT == S_IFDIR else {
            throw POSIXError(.EIO)
        }
        return anchor + "/" + name
    }
    public init(_ url: URL, create: Bool = false) throws {
        let path = Self.expandingSystemAliases(url)
        var current = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { throw POSIXError(.EIO) }
        do {
            for part in path.split(separator: "/") {
                guard part != ".", part != ".." else { throw POSIXError(.EINVAL) }
                let name = String(part)
                if create, mkdirat(current, name, 0o700) != 0, errno != EEXIST { throw POSIXError(.EIO) }
                let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw POSIXError(.ELOOP) }
                var info = stat()
                guard fstat(next, &info) == 0,
                      info.st_uid == getuid() || info.st_uid == 0,
                      info.st_mode & 0o022 == 0 || (info.st_uid == 0 && info.st_mode & S_ISVTX != 0) else {
                    close(next); throw POSIXError(.EPERM)
                }
                close(current); current = next
            }
            descriptor = current
        } catch { close(current); throw error }
    }
    deinit { close(descriptor) }
    public func regular(_ name: String) throws -> Bool {
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(.EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { throw POSIXError(.EPERM) }
        return true
    }
    public func read(_ name: String) throws -> Data {
        guard try regular(name) else { throw POSIXError(.ENOENT) }
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.ELOOP) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw POSIXError(.EPERM) }
        return try handle.readToEnd() ?? Data()
    }
    public func remove(_ name: String) throws {
        guard try regular(name) else { return }
        guard unlinkat(descriptor, name, 0) == 0 else { throw POSIXError(.EIO) }
    }
    public func write(_ data: Data, name: String) throws {
        _ = try regular(name)
        let temporary = ".visualizer-write-\(UUID().uuidString)"
        let fd = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd); unlinkat(descriptor, temporary, 0) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
        _ = try regular(name)
        guard renameat(descriptor, temporary, descriptor, name) == 0 else { throw POSIXError(.EIO) }
        _ = fsync(descriptor)
    }
}
