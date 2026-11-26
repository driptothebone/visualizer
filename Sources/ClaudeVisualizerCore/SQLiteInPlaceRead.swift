import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Opens an existing SQLite database without creating a persistent file in
/// its directory. Plain SQLITE_OPEN_READONLY can still create WAL sidecars.
public enum SQLiteInPlaceRead {
    public enum Layout {
        case rollbackJournal
        case walWithSidecars
        case walWithoutSidecars
        case unsafe
    }

    /// Only a routing hint: the file or journal mode can change after this.
    public static func layout(_ path: String) -> Layout {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 100,
              let handle = FileHandle(forReadingAtPath: path) else { return .unsafe }
        let header = try? handle.read(upToCount: 100)
        try? handle.close()
        guard let header, header.count == 100, header.prefix(16) == Data("SQLite format 3\0".utf8) else {
            return .unsafe
        }
        let isWAL = header[18] == 2 && header[19] == 2
        let wal = exists(path + "-wal"), shm = exists(path + "-shm"), journal = exists(path + "-journal")
        guard let wal, let shm, let journal else { return .unsafe }
        if !isWAL { return .rollbackJournal }
        if journal { return .unsafe }
        if wal && shm { return .walWithSidecars }
        if !wal && !shm { return .walWithoutSidecars }
        return .unsafe
    }

    /// A permission error or a symlink isn't evidence of absence.
    private static func exists(_ path: String) -> Bool? {
        var info = stat()
        if lstat(path, &info) == 0 { return (info.st_mode & S_IFMT) == S_IFREG ? true : nil }
        return errno == ENOENT ? false : nil
    }

    /// The caller owns the returned handle. The wrapper prevents persistent
    /// file creation even if the sidecars disappear between layout and open.
    /// SQLite opens shared memory outside xOpen; `readonly_shm` covers that.
    public static func open(_ path: String) -> OpaquePointer? {
        open(path, options: "mode=ro&readonly_shm=1")
    }

    /// Only for a caller that checks the source stamp and absence of a WAL or
    /// rollback journal before and after each statement. Never a WAL fallback.
    static func openImmutable(_ path: String) -> OpaquePointer? {
        open(path, options: "mode=ro&immutable=1&nolock=1&readonly_shm=1")
    }

    private static func open(_ path: String, options: String) -> OpaquePointer? {
        guard let vfs = NoCreateVFS.name else { return nil }
        var components = URLComponents(url: URL(fileURLWithPath: path), resolvingAgainstBaseURL: false)
        components?.query = options
        guard let uri = components?.string else { return nil }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(uri, &handle, flags, vfs) == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        return handle
    }
}

private enum NoCreateVFS {
    static let registeredName = "visualizer-no-create"
    static let name: String? = register() ? registeredName : nil

    private static func register() -> Bool {
        guard let base = sqlite3_vfs_find(nil) else { return false }
        let wrapper = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
        wrapper.initialize(to: base.pointee)
        // SQLite keeps the registration for the process's life.
        guard let name = strdup(registeredName) else {
            wrapper.deallocate()
            return false
        }
        wrapper.pointee.zName = UnsafePointer(name)
        wrapper.pointee.pAppData = UnsafeMutableRawPointer(base)
        wrapper.pointee.pNext = nil
        wrapper.pointee.xOpen = { vfs, filename, file, flags, outFlags in
            guard let vfs, let raw = vfs.pointee.pAppData else { return SQLITE_CANTOPEN }
            let base = raw.assumingMemoryBound(to: sqlite3_vfs.self)
            guard let open = base.pointee.xOpen else { return SQLITE_CANTOPEN }
            var adjusted = flags
            let persistent = SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_WAL | SQLITE_OPEN_MAIN_JOURNAL
                | SQLITE_OPEN_SUPER_JOURNAL
            if flags & persistent != 0 { adjusted &= ~SQLITE_OPEN_CREATE }
            return open(base, filename, file, adjusted, outFlags)
        }
        guard sqlite3_vfs_register(wrapper, 0) == SQLITE_OK else {
            free(name)
            wrapper.deallocate()
            return false
        }
        return true
    }
}
