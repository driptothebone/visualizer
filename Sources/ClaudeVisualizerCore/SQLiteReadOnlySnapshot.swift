#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A narrowly gated fallback for a checkpointed WAL database whose sidecars
/// are absent. Some read-only SQLite builds cannot open that state without
/// creating sidecars. Never declare the user's live database immutable: copy
/// it to private temporary storage, and reject the result if the source changed
/// or any journal appeared while copying/reading it.
public enum SQLiteReadOnlySnapshot {
    private static let maximumBytes: off_t = 256 * 1024 * 1024

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(_ path: String) {
            var value = stat()
            guard lstat(path, &value) == 0,
                  (value.st_mode & S_IFMT) == S_IFREG,
                  value.st_size >= 100, value.st_size <= maximumBytes else { return nil }
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    private static func hasNoSidecars(_ path: String) -> Bool {
        for suffix in ["-wal", "-shm", "-journal"] {
            var value = stat()
            // Permission errors and dangling symlinks are NOT absence.
            guard lstat(path + suffix, &value) != 0, errno == ENOENT else { return false }
        }
        return true
    }

    /// `execute` receives an immutable URI for the PRIVATE copy only. It must
    /// run a bounded read. Nothing writes to or repairs the provider's files.
    public static func read(databaseURL: URL, execute: (String) -> String?) -> String? {
        let path = databaseURL.path
        guard !Task.isCancelled,
              let before = Stamp(path), hasNoSidecars(path),
              let handle = try? FileHandle(forReadingFrom: databaseURL) else { return nil }
        let header = try? handle.read(upToCount: 100)
        try? handle.close()
        guard let header, header.count == 100,
              header.prefix(16) == Data("SQLite format 3\0".utf8),
              header[18] == 2, header[19] == 2 else { return nil }

        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("visualizer-sqlite-\(UUID().uuidString)", isDirectory: true)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        defer { try? manager.removeItem(at: folder) }
        let snapshot = folder.appendingPathComponent("snapshot.db")
        do {
            try manager.copyItem(at: databaseURL, to: snapshot)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshot.path)
        } catch { return nil }
        guard !Task.isCancelled, Stamp(path) == before, hasNoSidecars(path) else { return nil }
        let result = execute(snapshot.absoluteString + "?mode=ro&immutable=1")
        guard !Task.isCancelled, Stamp(path) == before, hasNoSidecars(path) else { return nil }
        return result
    }
}
