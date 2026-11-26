import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Issue #127 — unchanged inputs cause no work.
//
// visualizer polls (1 s fast scan, 3 s full scan), so some reading at idle is
// the price of noticing a change at all: a `stat`, a directory listing. What
// must not happen is everything DOWNSTREAM of that read running again when the
// read found nothing new — re-encoding and rewriting `state.json`, waking every
// export consumer, re-projecting Blob World's `/state`, or spawning a
// `/usr/bin/sqlite3` child for a database whose file stamp has not moved.
// The gates are here and in PublicationGates.swift; the app wires them in.

/// A read from a file-backed source (a SQLite database, a JSON file), reused
/// while the source's stamp (inode, size, modification time — whatever the
/// caller derives) is unchanged.
///
/// The stamp is taken before AND after a fresh read; the value is cached only
/// when both agree, so a read that raced a write is never pinned. A source
/// whose stamp cannot be taken is read every time and never cached.
public struct StampedReadCache<Stamp: Equatable & Sendable, Value: Sendable>: Sendable {
    private var entry: (stamp: Stamp, value: Value)?
    /// Counted for tests and measurements.
    public private(set) var readCount = 0
    public private(set) var reuseCount = 0

    public init() {}

    public mutating func value(
        stamp: () -> Stamp?,
        read: () -> Value?
    ) -> Value? {
        let before = stamp()
        if let before, let entry, entry.stamp == before {
            reuseCount += 1
            return entry.value
        }
        readCount += 1
        let value = read()
        guard let before, let value, stamp() == before else {
            if before == nil { entry = nil }
            return value
        }
        entry = (before, value)
        return value
    }

    public mutating func invalidate() { entry = nil }
}

/// The stamp of a SQLite database on disk: inode, size and modification time
/// of the file and of its `-wal` ("missing" when there is none). Any committed
/// write moves one of them; an idle database keeps the same string. nil when
/// the database file does not exist.
public enum SourceFileStamp {
    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    static func fileIdentity(_ url: URL) -> FileIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    public static func fileGeneration(_ url: URL) -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return errno == ENOENT ? "missing" : nil }
        #if canImport(Darwin)
        let mtime = info.st_mtimespec, ctime = info.st_ctimespec
        #else
        let mtime = info.st_mtim, ctime = info.st_ctim
        #endif
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(mtime.tv_sec):\(mtime.tv_nsec):\(ctime.tv_sec):\(ctime.tv_nsec)"
    }

    public static func databaseGeneration(_ databaseURL: URL) -> String? {
        let walURL = URL(fileURLWithPath: databaseURL.path + "-wal")
        guard let db = fileGeneration(databaseURL), db != "missing",
              let wal = fileGeneration(walURL) else { return nil }
        #if os(Linux)
        return "\(databaseURL.lastPathComponent):\(db)|\(walURL.lastPathComponent):\(wal)"
        #else
        return db + "|" + wal
        #endif
    }
}

public enum IdleReadRules {
    /// A throttled whole-source read (Hermes's weekly turn count, a scan of the
    /// whole week's `messages`) is reused while its source stamp and its key
    /// (the week) are unchanged, however old the reading. When the stamp moved
    /// it is still re-read at most once per `interval`, as before.
    public static func reusesThrottledRead<Stamp: Equatable, Key: Equatable>(
        cachedStamp: Stamp?, currentStamp: Stamp?,
        cachedKey: Key, currentKey: Key,
        cachedAt: Date, now: Date, interval: TimeInterval
    ) -> Bool {
        guard cachedKey == currentKey else { return false }
        if let cachedStamp, let currentStamp, cachedStamp == currentStamp { return true }
        let age = now.timeIntervalSince(cachedAt)
        return age >= 0 && age < interval
    }
}
