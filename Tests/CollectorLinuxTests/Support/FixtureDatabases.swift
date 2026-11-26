import Crypto
import Foundation
import SQLite3
import XCTest

/// SQLite fixture databases the tests build themselves, in their own temporary
/// folders, so no real tool database is ever opened. Values are fixture text
/// only (no real models, paths, prompts or accounts).
enum FixtureDatabases {
    /// A read-write connection the test owns. Kept open, it holds a WAL
    /// database's `-wal` and `-shm` the way a running tool does.
    final class Writer {
        private var handle: OpaquePointer?

        init(_ url: URL, create: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws {
            let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
            guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
                XCTFail("could not open the fixture database", file: file, line: line)
                throw CocoaError(.fileReadUnknown)
            }
            // A held writer must not checkpoint the WAL away on its own.
            try execute(["PRAGMA wal_autocheckpoint=0;"], file: file, line: line)
        }

        func execute(_ statements: [String], file: StaticString = #filePath, line: UInt = #line) throws {
            for sql in statements {
                var message: UnsafeMutablePointer<CChar>?
                guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
                    let text = message.map { String(cString: $0) } ?? "?"
                    sqlite3_free(message)
                    XCTFail("fixture SQL failed: \(text)", file: file, line: line)
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }

        func close() {
            if let handle { sqlite3_close(handle) }
            handle = nil
        }

        deinit { close() }
    }

    /// Creates a database, runs `statements` and closes it cleanly. A WAL
    /// database is checkpointed on that last close, so it is left with no
    /// sidecars, like a tool that has exited.
    static func create(_ url: URL, wal: Bool, _ statements: [String],
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let writer = try Writer(url, create: true, file: file, line: line)
        try writer.execute([wal ? "PRAGMA journal_mode=WAL;" : "PRAGMA journal_mode=DELETE;"] + statements,
                           file: file, line: line)
        writer.close()
    }

    /// A file's bytes digest, size, inode and mtime.
    struct Stamp: Equatable, CustomStringConvertible {
        let digest: String
        let size: UInt64
        let inode: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let data = FileManager.default.contents(atPath: url.path) else { return nil }
            digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            modified = attributes[.modificationDate] as? Date ?? .distantPast
        }

        var description: String { "\(digest.prefix(12)) \(size)B inode \(inode)" }
    }

    /// Every file in a folder with its stamp, to prove a read left the folder
    /// exactly as it was: no new sidecar, no changed byte.
    static func folderStamps(_ folder: URL) -> [String: Stamp] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var result: [String: Stamp] = [:]
        for name in names {
            result[name] = Stamp(folder.appendingPathComponent(name))
        }
        return result
    }

    /// Sets a file's modification time (the fixture clock is fixed).
    static func touch(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    static func text(_ value: String?) -> String {
        guard let value else { return "NULL" }
        return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}
