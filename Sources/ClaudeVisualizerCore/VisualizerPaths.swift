#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import SQLite3

/// The sole authority for Visualizer-owned files. Claude's own files remain in ~/.claude.
public enum VisualizerPaths {
    public static let relativeDirectory = "Library/Application Support/visualizer"
    public static func appDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(relativeDirectory, isDirectory: true)
    }

    public static func legacyDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".claude/visualizer", isDirectory: true)
    }

    public static var liveDirectory: URL {
        let fm = FileManager.default
        let old = legacyDirectory()
        let marker = appDirectory().appendingPathComponent(migrationMarker)
        return fm.fileExists(atPath: old.path) && !fm.fileExists(atPath: marker.path) ? old : appDirectory()
    }
    public static func file(_ name: String) -> URL { liveDirectory.appendingPathComponent(name) }
    public static let migrationMarker = ".migration-complete"

    /// Copy each legacy file without replacing any destination file. A marker is
    /// written only after all copies and the ledger have been verified. Retrying
    /// after interruption is safe: completed copies compare byte for byte.
    public static func migrate(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let fm = FileManager.default
        let source = legacyDirectory(home: home)
        guard fm.fileExists(atPath: source.path) else { return }
        let target = appDirectory(home: home)
        let marker = target.appendingPathComponent(migrationMarker)
        if fm.fileExists(atPath: marker.path) { return }
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: target)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = fm.enumerator(at: source, includingPropertiesForKeys: keys) else { return }
        for case let file as URL in entries {
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true { throw PathError.symbolicLink(file.lastPathComponent) }
            let sourcePath = source.resolvingSymlinksInPath().path
            let filePath = file.resolvingSymlinksInPath().path
            guard filePath.hasPrefix(sourcePath + "/") else { throw PathError.changedDuringCopy(file.lastPathComponent) }
            let relative = String(filePath.dropFirst(sourcePath.count + 1))
            let destination = target.appendingPathComponent(relative)
            if values.isDirectory == true {
                try SecureAtomicFileWriter.ensurePrivateDirectory(at: destination)
                continue
            }
            guard values.isRegularFile == true else { continue }
            // The SQLite snapshot below includes committed WAL content. Never
            // copy transient sidecars separately into a new database.
            if ["usage-ledger.db", "usage-ledger.db-wal", "usage-ledger.db-shm"].contains(relative) { continue }
            try SecureAtomicFileWriter.ensurePrivateDirectory(at: destination.deletingLastPathComponent())
            if fm.fileExists(atPath: destination.path) { continue } // destination may be newer
            let temporary = destination.deletingLastPathComponent().appendingPathComponent(".migrating-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: temporary) }
            try fm.copyItem(at: file, to: temporary)
            guard try sameBytes(file, temporary) else { throw PathError.changedDuringCopy(relative) }
            try fm.moveItem(at: temporary, to: destination)
        }
        let oldLedger = source.appendingPathComponent("usage-ledger.db")
        let newLedger = target.appendingPathComponent("usage-ledger.db")
        if fm.fileExists(atPath: oldLedger.path) && !fm.fileExists(atPath: newLedger.path) {
            let temporary = target.appendingPathComponent(".migrating-ledger-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: temporary) }
            try SQLiteSnapshot.copy(from: oldLedger, to: temporary)
            // A path migration is also a database replacement boundary; no
            // admission/period incarnation from the old location is portable.
            try UsageLedgerContentRevision.stripSnapshot(at: temporary)
            try UsageLedgerCompanion.invalidate(at: newLedger)
            try fm.moveItem(at: temporary, to: newLedger)
        }
        if fm.fileExists(atPath: newLedger.path) { try SQLiteSnapshot.check(newLedger) }
        try SecureAtomicFileWriter.write(Data("Migration complete. The old ~/.claude/visualizer folder was left untouched.\n".utf8), to: marker)
        let note = source.appendingPathComponent("README-visualizer-migration.txt")
        if !fm.fileExists(atPath: note.path) {
            try? SecureAtomicFileWriter.write(Data("Visualizer data now lives in ~/Library/Application Support/visualizer. This folder was left untouched for recovery.\n".utf8), to: note)
        }
    }

    static func sameBytes(_ a: URL, _ b: URL) throws -> Bool {
        let fm = FileManager.default
        let leftSize = (try fm.attributesOfItem(atPath: a.path))[.size] as? NSNumber
        let rightSize = (try fm.attributesOfItem(atPath: b.path))[.size] as? NSNumber
        guard leftSize == rightSize else { return false }
        func digest(_ url: URL) throws -> SHA256.Digest {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                hash.update(data: chunk)
            }
            return hash.finalize()
        }
        return try digest(a) == digest(b)
    }

    public enum PathError: Error {
        case symbolicLink(String), changedDuringCopy(String)
    }
}

/// Uses SQLite's backup API so a live WAL database is copied as one consistent snapshot.
public enum SQLiteSnapshot {
    public static func copy(from source: URL, to target: URL,
                            afterPinning: () throws -> Void = {}) throws {
        let sourceParent = try SecureDirectory(source.deletingLastPathComponent())
        let targetParent = try SecureDirectory(target.deletingLastPathComponent())
        // Both pins outlive every connection below: on Linux a route names the
        // held descriptor, so it must stay open until each connection closes.
        defer { withExtendedLifetime((sourceParent, targetParent)) {} }
        guard try sourceParent.regular(source.lastPathComponent) else { throw Error.open }
        let newDestination = try !targetParent.regular(target.lastPathComponent)
        for suffix in ["-wal", "-shm", "-journal"] {
            _ = try sourceParent.regular(source.lastPathComponent + suffix)
            _ = try targetParent.regular(target.lastPathComponent + suffix)
        }
        if newDestination { try targetParent.write(Data(), name: target.lastPathComponent) }
        try afterPinning()
        var input: OpaquePointer?
        var output: OpaquePointer?
        guard sqlite3_open_v2(try sourceParent.sqlitePath(source.lastPathComponent),
                              &input, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, pinnedVFS) == SQLITE_OK,
              let input else { if let input { sqlite3_close(input) }; throw Error.open }
        defer { sqlite3_close(input) }
        guard sqlite3_open_v2(try targetParent.sqlitePath(target.lastPathComponent),
                              &output, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, pinnedVFS) == SQLITE_OK,
              let destination = output else { if let output { sqlite3_close(output) }; throw Error.open }
        guard let backup = sqlite3_backup_init(destination, "main", input, "main") else {
            sqlite3_close(destination)
            throw Error.copy
        }
        let result = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        // A moved snapshot must be self-contained: carrying only its main
        // file while committed pages remain in a transient WAL loses data.
        let checkpoint = newDestination
            ? sqlite3_exec(destination, "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;", nil, nil, nil)
            : SQLITE_OK
        let closeResult = sqlite3_close(destination)
        guard result == SQLITE_DONE && finish == SQLITE_OK && checkpoint == SQLITE_OK && closeResult == SQLITE_OK else { throw Error.copy }
        try check(target.lastPathComponent, in: targetParent)
        if newDestination {
            for suffix in ["-wal", "-shm"] {
                try? targetParent.remove(target.lastPathComponent + suffix)
            }
        }
        let fd = openat(targetParent.descriptor, target.lastPathComponent, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw Error.open }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw Error.open }
    }

    public static func check(_ url: URL) throws {
        let parent = try SecureDirectory(url.deletingLastPathComponent())
        try check(url.lastPathComponent, in: parent)
    }

    private static func check(_ name: String, in parent: SecureDirectory) throws {
        guard try parent.regular(name) else { throw Error.open }
        var db: OpaquePointer?
        guard sqlite3_open_v2(try parent.sqlitePath(name),
                              &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, pinnedVFS) == SQLITE_OK,
              let db else { if let db { sqlite3_close(db) }; throw Error.open }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw Error.integrity }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              String(cString: sqlite3_column_text(statement, 0)) == "ok" else { throw Error.integrity }
    }

    public enum Error: Swift.Error { case open, copy, integrity }

    /// The VFS for a `SecureDirectory.sqlitePath(_:)` route. macOS: nil, the
    /// default VFS, since `/.vol/<dev>/<ino>` is not a link. Linux: the pinned
    /// directory VFS, since the default one refuses `/proc/self/fd` routes
    /// under NOFOLLOW (#168).
    #if os(Linux)
    static var pinnedVFS: String? { PinnedDirectorySQLite.vfsName }
    #else
    static var pinnedVFS: String? { nil }
    #endif
}
