import ClaudeVisualizerCore
import Foundation
import SQLite3

/// Read-only, WAL-safe access to a tool's own SQLite database (Hermes'
/// `state.db`, OpenCode's `opencode.db`).
///
/// The tool owns the file and may be writing it right now. The collector never
/// writes, checkpoints, recovers or repairs it, and must not leave anything
/// behind in the tool's folder. That decides how a database is opened:
///
/// - Rollback-journal database: opened in place, `SQLITE_OPEN_READONLY`. A
///   read-only reader creates no file.
/// - WAL database whose `-wal` AND `-shm` exist (the tool has it open):
///   opened in place, `SQLITE_OPEN_READONLY`. The reader joins the existing
///   sidecars and writes neither the database nor the WAL.
/// - WAL database with no sidecars at all (the tool closed it cleanly):
///   opening it in place, even read-only, CREATES `-wal` and `-shm` in the
///   tool's folder and leaves them there. So it is read through
///   `SQLiteReadOnlySnapshot` instead: a private copy, opened immutable, and
///   rejected when the source changed while it was read.
/// - Anything else (only one sidecar, a `-journal` beside a WAL file, not a
///   SQLite file): not read. The caller reports it as unreadable.
///
/// The tool may close the database, or change its journal mode, at any moment,
/// including between the layout check above and the open. So the layout check
/// only CHOOSES the way in; it is not what keeps the folder clean. An in-place
/// open can never create a file in the tool's folder, whatever the tool does:
/// - it goes through `NoCreateVFS`, which strips `SQLITE_OPEN_CREATE` from the
///   database, `-wal` and journal opens (a missing file fails the open instead
///   of being created), and with `readonly_shm=1`, which keeps SQLite from
///   creating a missing `-shm`;
/// - a reader that opens the path itself (the Core `OpenCodeSessionReader`) is
///   only run while this process holds its own read transaction on the same
///   database (a "pin", opened the same way). SQLite will not let the tool
///   delete the sidecars or switch the journal mode while that transaction is
///   open, so what the pin opened is still what the reader opens.
/// When the open fails because the state changed, the layout is checked once
/// more and the new state takes its own way in (for a database the tool just
/// closed: the private snapshot).
///
/// Every query has a row cap and a byte cap and a bounded busy timeout.
enum CollectorSQLite {
    /// Closing any raw descriptor can drop this process's SQLite locks on
    /// that file. Separate databases can be read concurrently. Two names
    /// for the same file, including hard links, must take turns. The ledger
    /// mirror takes guards across both tools and all their aliases at once.
    final class DatabaseAccess: @unchecked Sendable {
        typealias FileID = CollectorLedgerDatabaseMirror.FileID
        private let condition = NSCondition()
        private var readers = Set<FileID>()
        private var mirroring = false

        func beginRead(_ path: String) -> FileID? {
            // Recheck the identity after a wait. The tool may have rotated
            // its database while a previous reader was using it.
            while case .file(let file) = CollectorLedgerDatabaseMirror.presence(path) {
                condition.lock()
                defer { condition.unlock() }
                if !mirroring, readers.insert(file).inserted { return file }
                condition.wait()
            }
            return nil
        }

        func endRead(_ file: FileID) {
            condition.lock(); defer { condition.unlock() }
            readers.remove(file)
            condition.broadcast()
        }

        func beginMirror(isCancelled: () -> Bool) -> Bool {
            condition.lock(); defer { condition.unlock() }
            while mirroring || !readers.isEmpty {
                guard !isCancelled() else { return false }
                _ = condition.wait(until: Date().addingTimeInterval(0.05))
            }
            mirroring = true
            return true
        }

        func endMirror() {
            condition.lock(); defer { condition.unlock() }
            mirroring = false
            condition.broadcast()
        }
    }

    static let databaseAccess = DatabaseAccess()
    static let busyTimeoutMilliseconds: Int32 = 1_000
    /// More rows than any query here asks for (their SQL caps at 4097).
    static let maximumRows = 20_000
    static let maximumBytes = 16 * 1024 * 1024

    /// How a database was opened, for tests.
    enum Access: Equatable {
        case inPlace
        case privateSnapshot
    }

    /// One open read-only connection.
    final class Connection {
        fileprivate let handle: OpaquePointer

        fileprivate init(handle: OpaquePointer) {
            self.handle = handle
        }

        /// The rows of ONE statement as a JSON array of objects (column name
        /// to value), the shape `sqlite3 -json` prints and the Core decoders
        /// (`HermesSessionRules.decodeSQLiteSessionRows`, …) read. An empty
        /// result is `[]`. Nil when the statement does not prepare, a step
        /// fails, a cap is exceeded or a column holds a blob.
        func json(_ sql: String) -> Data? {
            var statement: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, &tail) == SQLITE_OK, let statement else {
                if let statement { sqlite3_finalize(statement) }
                return nil
            }
            defer { sqlite3_finalize(statement) }
            // Exactly one statement: a second one would be silently ignored.
            if let tail, !String(cString: tail).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
            // Read-only by construction, not by trust in the SQL text.
            guard sqlite3_stmt_readonly(statement) != 0 else { return nil }

            let columnCount = sqlite3_column_count(statement)
            let names = (0..<columnCount).map { String(cString: sqlite3_column_name(statement, $0)) }
            var rows: [[String: Any]] = []
            var bytes = 0
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, rows.count < CollectorSQLite.maximumRows else { return nil }
                var row: [String: Any] = [:]
                for index in 0..<columnCount {
                    let name = names[Int(index)]
                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_INTEGER:
                        row[name] = NSNumber(value: sqlite3_column_int64(statement, index))
                        bytes += 8
                    case SQLITE_FLOAT:
                        let value = sqlite3_column_double(statement, index)
                        guard value.isFinite else { return nil }
                        row[name] = NSNumber(value: value)
                        bytes += 8
                    case SQLITE_TEXT:
                        guard let text = sqlite3_column_text(statement, index) else { return nil }
                        let length = Int(sqlite3_column_bytes(statement, index))
                        row[name] = String(decoding: UnsafeBufferPointer(start: text, count: length), as: UTF8.self)
                        bytes += length
                    case SQLITE_NULL:
                        row[name] = NSNull()
                    default:
                        return nil
                    }
                }
                guard bytes <= CollectorSQLite.maximumBytes else { return nil }
                rows.append(row)
            }
            return try? JSONSerialization.data(withJSONObject: rows)
        }

        /// Starts a read transaction and keeps it open until the connection
        /// closes. While it is open SQLite holds the database's shared lock, so
        /// the tool cannot finish closing the database (which deletes the
        /// `-wal`/`-shm`) or change its journal mode meanwhile.
        /// False when the first read fails: the database is not readable
        /// the way it was classified.
        func pin() -> Bool {
            guard sqlite3_exec(handle, "BEGIN", nil, nil, nil) == SQLITE_OK else { return false }
            return integer("SELECT count(*) FROM sqlite_master") != nil
        }

        /// #190: SQLite's `SQLITE_FCNTL_HAS_MOVED` answer for this
        /// connection's database (false: not moved, true: renamed or
        /// deleted), nil when the VFS gives none. `NoCreateVFS` keeps the
        /// wrapped VFS's file methods, so it must answer like it (tests).
        var fileHasMoved: Bool? {
            var moved: Int32 = -1
            guard sqlite3_file_control(handle, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK,
                  moved == 0 || moved == 1 else { return nil }
            return moved == 1
        }

        /// One integer from the first row's first column.
        func integer(_ sql: String) -> Int? {
            guard let data = json(sql),
                  let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let first = rows.first, first.count == 1,
                  let value = first.values.first as? NSNumber else { return nil }
            return value.intValue
        }
    }

    /// Opens the database read-only (the rule above) and runs `body` on it.
    /// Nil when the file cannot be read safely, or when `body` returns nil.
    static func read<T>(databaseURL: URL, _ body: (Connection) -> T?) -> T? {
        readReportingAccess(databaseURL: databaseURL, body)?.value
    }

    /// `afterClassification` runs once, right after the layout was decided and
    /// before anything is opened: a test seam that stands for the tool
    /// closing or switching the database at that moment.
    static func readReportingAccess<T>(databaseURL: URL, afterClassification: (() -> Void)? = nil,
                                       _ body: (Connection) -> T?) -> (value: T, access: Access)? {
        let path = databaseURL.path
        guard let file = databaseAccess.beginRead(path) else { return nil }
        defer { databaseAccess.endRead(file) }
        // Two tries: the second is the answer to the database changing state
        // between the layout check and the open (see the type's comment).
        for attempt in 0..<2 {
            let chosen = SQLiteInPlaceRead.layout(path)
            if attempt == 0 { afterClassification?() }
            switch chosen {
            case .unsafe:
                return nil
            case .rollbackJournal, .walWithSidecars:
                if let value = openInPlace(path, body) { return (value, .inPlace) }
            case .walWithoutSidecars:
                var result: T?
                let ran = SQLiteReadOnlySnapshot.read(databaseURL: databaseURL) { uri in
                    result = open(uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, vfs: nil, body)
                    return result == nil ? nil : ""
                }
                // `SQLiteReadOnlySnapshot` returns nil when the source changed (or
                // a sidecar appeared) while it was copied or read: then the copy's
                // answer is not this generation's and is dropped.
                if ran != nil, let result { return (result, .privateSnapshot) }
            }
        }
        return nil
    }

    /// Hands a Core reader that opens a path itself (`OpenCodeSessionReader`)
    /// a path it may open read-only: the database itself when that is safe in
    /// place, else the private snapshot's copy. Nil when neither is safe.
    ///
    /// In place, `body` runs only while this process holds a read transaction
    /// on the database (see the type's comment), so the tool cannot close it
    /// and take its sidecars away, or change its journal mode, under the
    /// reader. `afterClassification` and `afterPin` are test seams for the tool
    /// doing exactly that at those two moments.
    static func withReadablePath<T>(databaseURL: URL, afterClassification: (() -> Void)? = nil,
                                    afterPin: (() -> Void)? = nil,
                                    _ body: (String) -> T?) -> (value: T, access: Access)? {
        let path = databaseURL.path
        guard let file = databaseAccess.beginRead(path) else { return nil }
        defer { databaseAccess.endRead(file) }
        for attempt in 0..<2 {
            let chosen = SQLiteInPlaceRead.layout(path)
            if attempt == 0 { afterClassification?() }
            switch chosen {
            case .unsafe:
                return nil
            case .rollbackJournal, .walWithSidecars:
                let pinned: T? = openInPlace(path) { connection in
                    guard connection.pin() else { return nil }
                    afterPin?()
                    return body(path)
                }
                if let pinned { return (pinned, .inPlace) }
            case .walWithoutSidecars:
                var result: T?
                let ran = SQLiteReadOnlySnapshot.read(databaseURL: databaseURL) { uri in
                    // The private copy lives in a 0700 folder of this process's
                    // own, removed afterwards; a reader may create sidecars there.
                    guard let copy = URLComponents(string: uri)?.path, !copy.isEmpty else { return nil }
                    result = body(copy)
                    return result == nil ? nil : ""
                }
                if ran != nil, let result { return (result, .privateSnapshot) }
            }
        }
        return nil
    }

    private static func openInPlace<T>(_ path: String, _ body: (Connection) -> T?) -> T? {
        guard let handle = SQLiteInPlaceRead.open(path) else { return nil }
        return read(handle, body)
    }

    private static func open<T>(_ target: String, flags: Int32, vfs: String?, _ body: (Connection) -> T?) -> T? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(target, &handle, flags | SQLITE_OPEN_FULLMUTEX, vfs) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        return read(handle, body)
    }

    private static func read<T>(_ handle: OpaquePointer, _ body: (Connection) -> T?) -> T? {
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, busyTimeoutMilliseconds)
        // Belt and braces: even a statement that would write is refused.
        sqlite3_exec(handle, "PRAGMA query_only=1;", nil, nil, nil)
        return body(Connection(handle: handle))
    }
}
