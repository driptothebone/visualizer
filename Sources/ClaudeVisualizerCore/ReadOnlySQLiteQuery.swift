import Foundation
import SQLite3

/// Bounded, in-process equivalent of sqlite3 -readonly -json. Never uses
/// immutable against a live source (it would ignore committed WAL frames).
public enum ReadOnlySQLiteQuery {
    final class Deadline {
        let end = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        var expired: Bool { Task.isCancelled || DispatchTime.now().uptimeNanoseconds >= end }
    }

    /// #150 round 6: one read-only connection for every query on ONE database
    /// inside a `withConnection` scope. Each query used to open its own
    /// connection, and every open parses the whole schema again (stock Hermes
    /// has dozens of tables, indexes and triggers) and starts with an empty
    /// page cache: about twenty opens per changed profile per scan. The scope
    /// changes nothing else: the same flags, busy timeout and per-statement
    /// deadline, each statement still in its own read transaction (it sees
    /// every commit before it starts), and the same snapshot fallback when a
    /// statement fails. The connection closes when the scope ends.
    ///
    /// #199: the scope is bound to the caller's REQUESTED path. When the
    /// handle opens, the requested path is resolved to its canonical path C
    /// (every component, symlinks included) and stat(C)'s device and inode
    /// are recorded; SQLite opens C itself, so it resolves nothing. Before
    /// every statement on the handle, after any statement that fails (#162),
    /// and once more after the step's last statement, `proven()` applies one
    /// rule: the requested path still resolves to C, SQLite still reports
    /// `SQLITE_FCNTL_HAS_MOVED == 0` for its descriptor, and stat(C) still
    /// names the recorded device and inode.
    /// Anything else (including a file control SQLite cannot answer) closes
    /// the handle for good. That step's results are then discarded unread by
    /// any cursor, and the step runs again on the per-query path, which is
    /// exactly what every read did before the shared connection existed.
    public final class Connection: @unchecked Sendable {
        let path: String
        /// True for the per-query redo of a step whose shared handle was
        /// refused: this connection never opens anything.
        public let isRedo: Bool
        private let lock = NSLock()
        private var handle: OpaquePointer?
        private var bound: (canonical: String, file: FileID)?
        /// Could not resolve or open: per query, nothing read through a handle.
        private var unavailable = false
        /// The handle's identity failed or was unknown: per query for the
        /// rest of the scope, nothing from this step is acknowledged.
        private var refused = false
        private var closed = false
        private var openCount = 0
        private var statementCount = 0
        /// Test seam: replaces the real open of the canonical path (e.g. to
        /// swap the file around it).
        var opener: (String, inout OpaquePointer?) -> Bool = { ReadOnlySQLiteQuery.open($0, &$1) }

        init(path: String, isRedo: Bool = false) {
            self.path = path
            self.isRedo = isRedo
        }

        /// Handles opened (at most one per scope) and statements run on it.
        public var opens: Int { lock.lock(); defer { lock.unlock() }; return openCount }
        public var statements: Int { lock.lock(); defer { lock.unlock() }; return statementCount }
        /// The shared handle's identity failed or was unknown in this scope.
        public var wasRefused: Bool { lock.lock(); defer { lock.unlock() }; return refused }

        /// true: everything read through the shared handle so far came from
        /// the file the requested path names now (or nothing was read
        /// through a handle). false: the handle is closed and this scope's
        /// step must not be acknowledged.
        fileprivate func proven() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return provenLocked()
        }

        private func provenLocked() -> Bool {
            guard !refused else { return false }
            guard let current = handle, let bound else { return true }
            if ReadOnlySQLiteQuery.canonicalPath(path) == bound.canonical,
               ReadOnlySQLiteQuery.hasMoved(current) == false,
               ReadOnlySQLiteQuery.fileID(bound.canonical) == bound.file {
                return true
            }
            sqlite3_close(current)
            handle = nil
            refused = true
            return false
        }

        /// nil: this scope has no usable connection; the caller keeps the
        /// per-query path. Otherwise the statement's result (nil = failed).
        fileprivate func read(_ sql: String) -> String?? {
            lock.lock(); defer { lock.unlock() }
            guard !closed, !isRedo, !refused, !unavailable else { return .none }
            if handle == nil {
                guard let canonical = ReadOnlySQLiteQuery.canonicalPath(path),
                      let file = ReadOnlySQLiteQuery.fileID(canonical) else {
                    unavailable = true
                    return .none
                }
                var opened: OpaquePointer?
                guard opener(canonical, &opened), let opened else {
                    unavailable = true
                    return .none
                }
                handle = opened
                bound = (canonical, file)
                openCount += 1
            }
            // The same rule before every statement, the first one included:
            // a file swapped between the stat and the open fails it here.
            guard provenLocked(), let handle else { return .none }
            statementCount += 1
            let result = ReadOnlySQLiteQuery.run(handle, sql: sql)
            // #162: the file can lose its identity WHILE the statement runs,
            // after the check above. Apple's SQLite invalidates a renamed
            // file's descriptor from an asynchronous vnode event, so a rename
            // just before the check can land between the check and the read:
            // the statement then fails on a handle that no longer reads the
            // file at the path. That failure is not an answer about the
            // database. Check again: if the identity is gone, the handle is
            // refused (the step runs again per query) and this query reads
            // per query now. A failure on a handle that still proves its
            // identity is returned as before.
            if result == nil, !provenLocked() { return .none }
            return .some(result)
        }

        /// The check after the step's last statement, then the close.
        fileprivate func finish() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let result = provenLocked()
            closed = true
            if let handle { sqlite3_close(handle) }
            handle = nil
            return result
        }
    }

    fileprivate struct FileID: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    fileprivate static func fileID(_ path: String) -> FileID? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileID(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino))
    }

    /// The path with every component resolved (realpath), nil if it names nothing.
    fileprivate static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// false: SQLite reports the file it opened is still the file at its
    /// path. true: moved, replaced or removed. nil: SQLite cannot say (a VFS
    /// without the control, or an invalid answer), which is never proof.
    fileprivate static func hasMoved(_ db: OpaquePointer) -> Bool? {
        var moved: Int32 = -1
        guard sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK,
              moved == 0 || moved == 1 else { return nil }
        return moved == 1
    }

    @TaskLocal private static var scope: Connection?

    /// Runs `body` (one step) with one shared read-only connection to
    /// `databaseURL`. Only queries for that exact path share it; nested
    /// scopes for another database keep their own. The connection never
    /// outlives `body`. If the handle's identity is refused at any point, or
    /// fails the check after the step's last statement, `body`'s result is
    /// discarded and `body` runs again on the per-query path (#199).
    public static func withConnection<T>(databaseURL: URL, _ body: (Connection) throws -> T) rethrows -> T {
        let connection = Connection(path: databaseURL.path)
        let result: T
        do {
            result = try $scope.withValue(connection) { try body(connection) }
        } catch {
            _ = connection.finish()
            throw error
        }
        if connection.finish() { return result }
        let redo = Connection(path: databaseURL.path, isRedo: true)
        return try $scope.withValue(redo) { try body(redo) }
    }

    /// true unless a shared connection scope for this exact path exists and
    /// cannot prove the identity of what it read (see `Connection`). A
    /// cursor checks it after its last statement, before it accepts or
    /// acknowledges anything.
    static func sharedReadsAreProven(databaseURL: URL) -> Bool {
        guard let scope, scope.path == databaseURL.path else { return true }
        return scope.proven()
    }

    /// One read step whose result is only kept when the shared handle proves
    /// its identity after the step; otherwise the step runs again per query.
    static func provenStep<T>(databaseURL: URL, _ body: () -> T) -> T {
        if sharedReadsAreProven(databaseURL: databaseURL) {
            let result = body()
            if sharedReadsAreProven(databaseURL: databaseURL) { return result }
        }
        return $scope.withValue(nil) { body() }
    }

    public static func query(databaseURL: URL, sql: String) -> String? {
        let direct: String?
        if let scope, scope.path == databaseURL.path, case .some(let result) = scope.read(sql) {
            direct = result
        } else {
            direct = read(databaseURL.path, sql: sql)
        }
        if let direct { return direct }
        // Checkpointed WAL with no sidecars: immutable is safe ONLY on the
        // existing stamp-verified private copy, never on Hermes' own database.
        return SQLiteReadOnlySnapshot.read(databaseURL: databaseURL) { uri in
            guard let check = read(uri, sql: "PRAGMA quick_check"),
                  let rows = try? JSONSerialization.jsonObject(with: Data(check.utf8)) as? [[String: String]],
                  rows == [["quick_check": "ok"]] else { return nil }
            return read(uri, sql: sql)
        }
    }

    /// Read bound metadata batches from one SQLite snapshot or discard them
    /// all. The caller may request the lock-free URI only with a before/after
    /// file stamp and no-WAL/no-rollback-journal guard. The ordinary path keeps
    /// SQLite's locking and never substitutes an immutable read for a WAL.
    static func queryWithoutCreatingSidecars(databaseURL: URL, sql: String, parameterBatches: [[String]],
                                              immutable: Bool) -> [String]? {
        let path = databaseURL.path
        let opened: OpaquePointer?
        if immutable {
            opened = SQLiteInPlaceRead.openImmutable(path)
        } else {
            switch SQLiteInPlaceRead.layout(path) {
            case .unsafe, .walWithoutSidecars: return nil
            case .rollbackJournal, .walWithSidecars: opened = SQLiteInPlaceRead.open(path)
            }
        }
        guard let db = opened else { return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1_000)
        // The immutable attempt can overlap a truncate. Use buffered reads, not
        // a mapping that could fault before the caller can reject the stamp.
        let settings = immutable ? "PRAGMA query_only=1; PRAGMA mmap_size=0" : "PRAGMA query_only=1"
        guard sqlite3_exec(db, settings, nil, nil, nil) == SQLITE_OK, hasMoved(db) == false,
              sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        let deadline = Deadline()
        var results: [String] = []
        for parameters in parameterBatches {
            guard let result = run(db, sql: sql, parameters: parameters, deadline: deadline) else { return nil }
            results.append(result)
        }
        return hasMoved(db) == false ? results : nil
    }

    fileprivate static func open(_ path: String, _ handle: inout OpaquePointer?) -> Bool {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db = handle else {
            if let handle { sqlite3_close(handle) }
            handle = nil
            return false
        }
        sqlite3_busy_timeout(db, 100)
        return true
    }

    private static func read(_ path: String, sql: String) -> String? {
        var handle: OpaquePointer?
        guard open(path, &handle), let db = handle else { return nil }
        defer { sqlite3_close(db) }
        return run(db, sql: sql)
    }

    private static func run(_ db: OpaquePointer, sql: String, parameters: [String] = [],
                            deadline: Deadline = Deadline()) -> String? {
        sqlite3_progress_handler(db, 1000, { context in
            guard let context else { return 1 }
            return Unmanaged<Deadline>.fromOpaque(context).takeUnretainedValue().expired ? 1 : 0
        }, Unmanaged.passUnretained(deadline).toOpaque())
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_stmt_readonly(statement) != 0,
              sqlite3_bind_parameter_count(statement) == parameters.count else { return nil }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in parameters.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else { return nil }
        }
        var rows: [[String: Any]] = [], bytes = 0
        while !deadline.expired {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE {
                guard let data = try? JSONSerialization.data(withJSONObject: rows), data.count <= 8 * 1024 * 1024 else { return nil }
                // #159: successful zero rows is [], never an unavailable read.
                return String(data: data, encoding: .utf8)
            }
            guard status == SQLITE_ROW, rows.count < 50_000 else { return nil }
            var row: [String: Any] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_NULL: row[name] = NSNull()
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(statement, column)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(statement, column)
                case SQLITE_TEXT:
                    let size = Int(sqlite3_column_bytes(statement, column))
                    bytes += size
                    guard bytes <= 8 * 1024 * 1024, let text = sqlite3_column_text(statement, column) else { return nil }
                    row[name] = String(decoding: UnsafeBufferPointer(start: text, count: size), as: UTF8.self)
                default: return nil // No BLOB input is part of this surface.
                }
            }
            rows.append(row)
        }
        return nil
    }
}
