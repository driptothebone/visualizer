#if os(Linux)
import Foundation
import Glibc
import SQLite3

/// Lets SQLite open a file inside a `SecureDirectory` on Linux without losing
/// the directory pin (#168).
///
/// `SecureDirectory.sqlitePath(_:)` reaches a held directory on Linux through
/// `/proc/self/fd/<fd>/<name>`. The default unix VFS cannot open that route
/// safely: its `xFullPathname` lstat-walks every component and rewrites each
/// symlink it meets into the link's text. `/proc/self` and `/proc/self/fd/<fd>`
/// are links, so it reports `SQLITE_OK_SYMLINK`, which `SQLITE_OPEN_NOFOLLOW`
/// turns into `SQLITE_CANTOPEN_SYMLINK` (primary code 14). Dropping NOFOLLOW
/// would not help: SQLite would then open the directory's current textual
/// path, resolved again from `/` for the database and for every later
/// `-journal`, `-wal` and `-shm` open, so a swapped ancestor would redirect it.
///
/// This VFS is the unix VFS with one change. Its `xFullPathname` accepts only a
/// `/proc/self/fd/<fd>/<name>` route whose `<fd>` is an open directory and whose
/// `<name>` is one plain component that is not a symlink, and returns it
/// unchanged. The kernel then resolves `<fd>` to the held directory itself (not
/// to a name) on every open SQLite makes, and the unix VFS opens the database,
/// journal, WAL and shm with `O_NOFOLLOW`. Every other name is refused, so the
/// VFS never follows a link, and an open with it still passes
/// `SQLITE_OPEN_NOFOLLOW`. Locking, WAL and shm are the unix VFS's own; SQLite
/// shares its per-inode lock state with connections opened by ordinary paths.
///
/// The caller must keep the `SecureDirectory` alive until every connection
/// opened through its route is closed: the route names its descriptor.
enum PinnedDirectorySQLite {
    static let registeredName = "visualizer-pinned-directory"
    static let routePrefix = "/proc/self/fd/"

    /// The VFS name once it is registered; nil when it could not be, in which
    /// case an open falls back to the default VFS and NOFOLLOW refuses the
    /// route (fails closed).
    static let vfsName: String? = register() ? registeredName : nil

    /// The descriptor and file name of an accepted route, or nil.
    static func route(_ path: String) -> (descriptor: Int32, name: String)? {
        guard path.hasPrefix(routePrefix) else { return nil }
        let rest = path.dropFirst(routePrefix.count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let digits = rest[..<slash]
        let name = String(rest[rest.index(after: slash)...])
        guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy({ ("0"..."9").contains($0) }),
              digits.first != "0" || digits.count == 1,
              let descriptor = Int32(digits),
              !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            return nil
        }
        var held = stat()
        guard fstat(descriptor, &held) == 0, held.st_mode & S_IFMT == S_IFDIR else { return nil }
        var entry = stat()
        if fstatat(descriptor, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 {
            guard entry.st_mode & S_IFMT != S_IFLNK else { return nil }
        } else if errno != ENOENT {
            return nil
        }
        return (descriptor, name)
    }

    fileprivate static func fullPathname(_ input: UnsafePointer<CChar>?, _ count: Int32,
                                         _ output: UnsafeMutablePointer<CChar>?) -> Int32 {
        guard let input, let output, count > 0 else { return SQLITE_CANTOPEN }
        let path = String(cString: input)
        guard route(path) != nil else { return SQLITE_CANTOPEN }
        let bytes = Array(path.utf8CString)
        guard bytes.count <= Int(count) else { return SQLITE_CANTOPEN }
        bytes.withUnsafeBufferPointer { buffer in
            output.update(from: buffer.baseAddress!, count: buffer.count)
        }
        return SQLITE_OK
    }

    private static func register() -> Bool {
        guard let base = sqlite3_vfs_find("unix") ?? sqlite3_vfs_find(nil) else { return false }
        let wrapper = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
        wrapper.initialize(to: base.pointee)
        // Never freed: SQLite keeps the registration for the process's life.
        wrapper.pointee.zName = UnsafePointer(strdup(registeredName))
        // The wrapped VFS, for `xOpen`. The unix VFS reads its own `pAppData`
        // only inside its own `xOpen`, which is handed `base`; its other entry
        // points ignore the VFS argument.
        wrapper.pointee.pAppData = UnsafeMutableRawPointer(base)
        wrapper.pointee.pNext = nil
        wrapper.pointee.xOpen = { vfs, filename, file, flags, outFlags in
            guard let vfs, let raw = vfs.pointee.pAppData else { return SQLITE_CANTOPEN }
            let base = raw.assumingMemoryBound(to: sqlite3_vfs.self)
            guard let open = base.pointee.xOpen else { return SQLITE_CANTOPEN }
            return open(base, filename, file, flags, outFlags)
        }
        wrapper.pointee.xFullPathname = { _, input, count, output in
            PinnedDirectorySQLite.fullPathname(input, count, output)
        }
        return sqlite3_vfs_register(wrapper, 0) == SQLITE_OK
    }
}
#endif
