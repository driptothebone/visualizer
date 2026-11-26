import Foundation
import SQLite3
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// C2 is disposable, local acceleration, never part of the v7 ledger schema.
/// TEMP triggers commit a dirty seal and observed file identity with main DML.
/// Post-commit acknowledgement records the actual main/WAL identity under a
/// write reservation. Unknown identities scan at most once per process; further
/// uncertainty rebuilds disposable C2 without scanning. No stat/count aggregate
/// is used as a content fingerprint.
enum UsageLedgerCompanion {
    static func url(for ledger: URL) -> URL {
        ledger.deletingPathExtension().appendingPathExtension("c2.db")
    }

    /// Explicit restore/undo must invalidate even an identical database.
    static func invalidate(at ledger: URL) throws {
        let url = self.url(for: ledger)
        let parent = try SecureDirectory(url.deletingLastPathComponent())
        guard try parent.regular(url.lastPathComponent) else { return }
        var opened: OpaquePointer?
        let openedStatus = sqlite3_open_v2(try parent.sqlitePath(url.lastPathComponent), &opened,
                                           SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, SQLiteSnapshot.pinnedVFS)
        guard openedStatus == SQLITE_OK, let db = opened else {
            if let opened { sqlite3_close(opened) }
            if [SQLITE_CORRUPT, SQLITE_NOTADB].contains(openedStatus & 0xff) { return }
            throw SQLiteSnapshot.Error.open
        }
        defer { sqlite3_close(db) }
        let status = sqlite3_exec(db, "DROP TABLE IF EXISTS companion_seal", nil, nil, nil)
        // An unreadable/corrupt cache already cannot authorize a reader. Do not
        // let it prevent restoring the authoritative main ledger. Busy/IO errors
        // on an otherwise usable cache still abort: invalidation is mandatory.
        guard status == SQLITE_OK || [SQLITE_CORRUPT, SQLITE_NOTADB].contains(status & 0xff) else { throw SQLiteSnapshot.Error.copy }
    }

    static let sealSQL = "CREATE TABLE companion_seal(id INTEGER PRIMARY KEY CHECK(id=1), digest TEXT)"
    static let identitySQL = "CREATE TABLE companion_identity(id INTEGER PRIMARY KEY CHECK(id=1), observed TEXT, committed TEXT)"

    /// The main ledger file a connection opened (#190): `lstat` device and
    /// inode, proven at open by SQLite's own `SQLITE_FCNTL_HAS_MOVED`.
    struct BoundFile: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        init(_ info: stat) {
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(truncatingIfNeeded: info.st_ino)
        }
        func names(_ info: stat) -> Bool { self == BoundFile(info) }
    }

    /// SQLite's answer to "has the file this connection opened been renamed
    /// or deleted?": `false` only for `SQLITE_OK` with 0, `true` for 1, nil
    /// when the VFS does not answer. Apple's SQLite answers a renamed file with
    /// `SQLITE_IOERR_VNODE` (6922) instead of 1, and an in-memory or unknown VFS
    /// gives `SQLITE_NOTFOUND`: neither is proof either way, so only `false`
    /// ever counts as proof.
    static func hasMoved(_ db: OpaquePointer) -> Bool? {
        var moved: Int32 = -1
        guard sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK,
              moved == 0 || moved == 1 else { return nil }
        return moved == 1
    }

    /// #190: binds a connection, right after `sqlite3_open_v2`, to the file at
    /// `path`. The same `lstat` device and inode before and after, with SQLite
    /// answering `HAS_MOVED == 0` in between, prove the name still reaches the
    /// file SQLite opened. nil means unbound: that connection never reads an
    /// identity, so its companion is never trusted or acknowledged.
    static func bind(_ db: OpaquePointer, path: String) -> BoundFile? {
        var first = stat(), second = stat()
        guard lstat(path, &first) == 0, first.st_mode & S_IFMT == S_IFREG,
              hasMoved(db) == false,
              lstat(path, &second) == 0, BoundFile(first) == BoundFile(second) else { return nil }
        return BoundFile(first)
    }

    /// ctime is intentional: restoring mtime with touch/utimensat must not hide
    /// a same-size rewrite (including reuse of already allocated WAL frames).
    /// Header bytes include the main change counter and WAL checkpoint sequence,
    /// salts and checksum. Missing/unreadable/unstable observations fail closed.
    ///
    /// #206: the process never opens and closes the live ledger's main file
    /// outside SQLite. A `close()` of ANY descriptor for an inode drops every
    /// POSIX lock this process holds on it, including the SHARED lock SQLite
    /// keeps while a WAL connection is open; another process could then switch
    /// the ledger out of WAL or delete `-wal`/`-shm` under the live store. The
    /// main header is therefore read through the connection's own file handle
    /// (`SQLITE_FCNTL_FILE_POINTER` + `xRead`): no new descriptor, and the bytes
    /// come from the inode SQLite opened. Its stat comes from `lstat` before and
    /// after the read, which must agree with each other and name `bound`. A VFS
    /// that does not hand out its file or read it gives an unknown identity,
    /// never a raw open. The `-wal` read stays a plain open (SQLite keeps no
    /// POSIX lock on `-wal`); `-shm` is never opened.
    static func fileIdentity(_ path: String, db: OpaquePointer, bound: BoundFile?) throws -> String {
        guard let bound else { throw SQLiteSnapshot.Error.open }
        func stamp(_ info: stat, _ header: [UInt8]) -> String {
            #if canImport(Darwin)
            let m = info.st_mtimespec, c = info.st_ctimespec
            #else
            let m = info.st_mtim, c = info.st_ctim
            #endif
            return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(m.tv_sec):\(m.tv_nsec):\(c.tv_sec):\(c.tv_nsec):" + Data(header).base64EncodedString()
        }
        func unchanged(_ a: stat, _ b: stat) -> Bool {
            #if canImport(Darwin)
            let times = a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
                && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            #else
            let times = a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec
                && a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec
            #endif
            return times && a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
        }
        func main() throws -> String {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, bound.names(info) else { throw SQLiteSnapshot.Error.open }
            var file: UnsafeMutablePointer<sqlite3_file>?
            guard sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
                  let file, let methods = file.pointee.pMethods, let read = methods.pointee.xRead else { throw SQLiteSnapshot.Error.open }
            let expected = min(100, Int(info.st_size))
            var bytes = [UInt8](repeating: 0, count: 100)
            let status = bytes.withUnsafeMutableBytes { read(file, $0.baseAddress, 100, 0) }
            // A file shorter than the header reads short (SQLite zero-fills):
            // SQLITE_IOERR_SHORT_READ, a macro Swift does not import.
            let shortRead = SQLITE_IOERR | (2 << 8)
            guard status == (expected == 100 ? SQLITE_OK : shortRead) else { throw SQLiteSnapshot.Error.open }
            var after = stat()
            guard lstat(path, &after) == 0, unchanged(info, after) else { throw SQLiteSnapshot.Error.open }
            return stamp(info, Array(bytes.prefix(expected)))
        }
        func wal() throws -> String {
            let file = path + "-wal"
            var info = stat()
            guard lstat(file, &info) == 0 else {
                if errno == ENOENT { return "absent" }
                throw SQLiteSnapshot.Error.open
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw SQLiteSnapshot.Error.open }
            // SQLite may remove a fully checkpointed empty WAL on last close.
            // Neither an absent nor an empty WAL contains a commit.
            if info.st_size == 0 { return "absent" }
            let fd = open(file, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { throw SQLiteSnapshot.Error.open }
            defer { close(fd) }
            var bytes = [UInt8](repeating: 0, count: 32)
            let count = pread(fd, &bytes, 32, 0)
            guard count == min(32, Int(info.st_size)) else { throw SQLiteSnapshot.Error.open }
            var after = stat()
            guard fstat(fd, &after) == 0, unchanged(info, after) else { throw SQLiteSnapshot.Error.open }
            return stamp(info, Array(bytes.prefix(count)))
        }
        return try main() + "|" + wal()
    }

    private final class Verification: @unchecked Sendable {
        let lock = NSLock()
        var fingerprinted: Set<String> = []
        var integrityChecked: Set<String> = []
    }
    private static let verification = Verification()

    /// One scan per ledger per process, only on unknown identity. Further
    /// untracked changes fail closed without a scan, rebuilding disposable C2.
    static func claimFingerprint(_ path: String) -> Bool {
        verification.lock.lock(); defer { verification.lock.unlock() }
        return verification.fingerprinted.insert(path).inserted
    }

    static func verificationCounts(for path: String) -> (fingerprints: Int, integrityChecks: Int) {
        verification.lock.lock(); defer { verification.lock.unlock() }
        var info = stat()
        let present = lstat(url(for: URL(fileURLWithPath: path)).path, &info) == 0
        return (verification.fingerprinted.contains(path) ? 1 : 0,
                present && verification.integrityChecked.contains("\(info.st_dev):\(info.st_ino)") ? 1 : 0)
    }

    /// Called once by the first main-table trigger of a transaction. SQLite
    /// rolls this observed identity and NULL admission back with the main DML.
    static func registerIdentity(on db: OpaquePointer, path: String, bound: BoundFile?) throws {
        let context = Unmanaged.passRetained(IdentityContext(path: path, bound: bound)).toOpaque()
        let result = sqlite3_create_function_v2(db, "ledger_file_identity", 0, SQLITE_UTF8, context, { ctx, _, _ in
            guard let ctx, let raw = sqlite3_user_data(ctx), let db = sqlite3_context_db_handle(ctx) else { return }
            let context = Unmanaged<IdentityContext>.fromOpaque(raw).takeUnretainedValue()
            do {
                // The trigger runs on this connection, under its mutex.
                let value = try UsageLedgerCompanion.fileIdentity(context.path, db: db, bound: context.bound)
                value.withCString { sqlite3_result_text(ctx, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            } catch { sqlite3_result_null(ctx) }
        }, nil, nil, { raw in if let raw { Unmanaged<IdentityContext>.fromOpaque(raw).release() } })
        guard result == SQLITE_OK else { throw SQLiteSnapshot.Error.open }
    }

    private final class IdentityContext {
        let path: String
        let bound: BoundFile?
        init(path: String, bound: BoundFile?) { self.path = path; self.bound = bound }
    }

    static func integrityOK(_ store: UsageLedgerStore, file: String) throws -> Bool {
        var info = stat()
        guard lstat(file, &info) == 0 else { return false }
        let key = "\(info.st_dev):\(info.st_ino)"
        verification.lock.lock(); defer { verification.lock.unlock() }
        if verification.integrityChecked.contains(key) { return true }
        let ok = try store.withStatement("PRAGMA c2.quick_check") { st in
            try store.stepRow(st) && store.columnText(st, 0) == "ok" && !store.stepRow(st)
        }
        if ok { verification.integrityChecked.insert(key) }
        return ok
    }

    static func schemaIsValid(_ store: UsageLedgerStore) throws -> Bool {
        func canonical(_ sql: String) -> String {
            sql.replacingOccurrences(of: "IF NOT EXISTS ", with: "")
                .replacingOccurrences(of: "c2.", with: "")
                .filter { !$0.isWhitespace && $0 != ";" }.lowercased()
        }
        let expected = Set(([sealSQL, identitySQL, UsageLedgerContentRevision.createState]
            + UsageLedgerRollups.stateStatements
            + UsageLedgerRollups.Table.allCases.flatMap(\.createStatements)).map(canonical))
        let actual = try store.withStatement("SELECT sql FROM c2.sqlite_master WHERE sql IS NOT NULL") { st -> Set<String> in
            var out: Set<String> = []
            while try store.stepRow(st) { out.insert(canonical(store.columnText(st, 0)!)) }
            return out
        }
        return actual == expected
    }

    static func fingerprint(_ store: UsageLedgerStore) throws -> String {
        var hash = SHA256()
        func feed(_ bytes: Data) {
            hash.update(data: Data("\(bytes.count):".utf8)); hash.update(data: bytes)
        }
        func quote(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let tables = try store.withStatement("SELECT name,sql FROM main.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") { st -> [(String, String)] in
            var result: [(String, String)] = []
            while try store.stepRow(st) { result.append((store.columnText(st, 0)!, store.columnText(st, 1) ?? "")) }
            return result
        }
        feed(Data("v7-companion-seal-1".utf8))
        for (table, schema) in tables {
            feed(Data(schema.utf8))
            // Every v7 table has a primary key. Include every column and every
            // persistent table, including coverage, pricing and source cursors.
            let columns = try store.withStatement("PRAGMA main.table_info(\(quote(table)))") { st -> [String] in
                var all: [String] = [], keys: [(Int64, String)] = []
                while try store.stepRow(st) {
                    let name = quote(store.columnText(st, 1)!)
                    all.append(name)
                    if let ordinal = store.columnInt64(st, 5), ordinal > 0 { keys.append((ordinal, name)) }
                }
                return keys.isEmpty ? all : keys.sorted { $0.0 < $1.0 }.map(\.1)
            }
            let filter = table == "ledger_metadata" ? " WHERE key NOT LIKE 'session_attribution_stamp.%'" : ""
            try store.withStatement("SELECT * FROM main.\(quote(table))\(filter) ORDER BY \(columns.joined(separator: ","))") { st in
                while try store.stepRow(st) {
                    var row = Data()
                    for i in 0..<sqlite3_column_count(st) {
                        let type = sqlite3_column_type(st, i)
                        row.append(UInt8(type))
                        if type == SQLITE_INTEGER {
                            var value = sqlite3_column_int64(st, i).bigEndian
                            row.append(contentsOf: "8:".utf8)
                            withUnsafeBytes(of: &value) { row.append(contentsOf: $0) }
                        } else if type == SQLITE_FLOAT {
                            var value = sqlite3_column_double(st, i).bitPattern.bigEndian
                            row.append(contentsOf: "8:".utf8)
                            withUnsafeBytes(of: &value) { row.append(contentsOf: $0) }
                        } else {
                            let count = Int(sqlite3_column_bytes(st, i))
                            row.append(contentsOf: "\(count):".utf8)
                            if count > 0, let bytes = sqlite3_column_blob(st, i) {
                                row.append(bytes.assumingMemoryBound(to: UInt8.self), count: count)
                            }
                        }
                    }
                    feed(row)
                }
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension UsageLedgerStore {
    func companionVersion() throws -> String {
        let versions = try ["main", "c2"].map { schema in
            try withStatement("PRAGMA \(schema).data_version") { st in
                _ = try stepRow(st); return String(columnInt64(st, 0) ?? -1)
            }
        }.joined(separator: ":")
        guard companionReadOnly else { return versions }
        // An immutable main handle (the no-WAL read-only fallback) has no
        // data_version notifications. File stamps only revoke this handle;
        // admission requires a matching committed identity or the exact digest.
        let stamps = [path, path + "-wal"].map { file -> String in
            var info = stat()
            guard lstat(file, &info) == 0 else { return "absent" }
            #if canImport(Darwin)
            let modified = info.st_mtimespec, changed = info.st_ctimespec
            #else
            let modified = info.st_mtim, changed = info.st_ctim
            #endif
            return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(modified.tv_sec):\(modified.tv_nsec):\(changed.tv_sec):\(changed.tv_nsec)"
        }.joined(separator: ":")
        return versions + ":" + stamps
    }

    func companionIsCurrent() -> Bool {
        guard let version = companionValidatedVersion else { return false }
        return (try? companionVersion()) == version
    }

    /// The ledger's identity as this connection sees it (#206): read through
    /// its own file handle, from the file it is bound to (#190).
    func ledgerFileIdentity() throws -> String {
        try UsageLedgerCompanion.fileIdentity(path, db: requireOpen(), bound: boundLedgerFile)
    }

    /// #190: the identity this connection may record as `committed`. Only a
    /// bound connection that is still in WAL, whose file SQLite says has not
    /// moved (an unanswered `HAS_MOVED` is no proof) and whose path still names
    /// that file may acknowledge. Anything else throws: nothing is
    /// acknowledged, the next open sees an untracked change and rebuilds
    /// only the disposable companion. The v7 ledger is never touched.
    func acknowledgeableLedgerIdentity() throws -> String {
        let db = try requireOpen()
        guard UsageLedgerCompanion.hasMoved(db) == false,
              try queryText("PRAGMA main.journal_mode;")?.lowercased() == "wal" else {
            throw UsageLedgerError.invalidArgument("ledger file identity not proven")
        }
        return try ledgerFileIdentity()
    }

    /// Validate a read snapshot, then version-check any short cache reset.
    func openCompanion(readOnly: Bool, force: Bool = false) throws {
        companionReadOnly = readOnly
        try UsageLedgerCompanion.registerIdentity(on: requireOpen(), path: path, bound: boundLedgerFile)
        let url = UsageLedgerCompanion.url(for: URL(fileURLWithPath: path))
        // Hold this directory for the attachment lifetime, including Linux
        // /proc/fd sidecar paths. Never reopen through a replaceable parent.
        let directory = try SecureDirectory(url.deletingLastPathComponent())
        companionDirectory = directory
        let exists = try directory.regular(url.lastPathComponent)
        for suffix in ["-wal", "-shm", "-journal"] { _ = try directory.regular(url.lastPathComponent + suffix) }
        if readOnly && !exists { return }
        if !exists { try SecureAtomicFileWriter.write(Data(), to: url) }
        let pinnedPath = try directory.sqlitePath(url.lastPathComponent)
        guard Self.posixMode(pinnedPath) == 0o600 else {
            if readOnly { return }
            throw UsageLedgerError.insecurePermissions(path: url.path, mode: Self.posixMode(pinnedPath) ?? 0)
        }
        // URI read-only attachment cannot create a missing companion or sidecar.
        var target = "file:" + Self.sqliteURIPath(pinnedPath) + (readOnly ? "?mode=ro" : "?mode=rw")
        if let vfs = SQLiteSnapshot.pinnedVFS { target += "&vfs=" + Self.sqliteURIPath(vfs) }
        do {
            try withStatement("ATTACH DATABASE ? AS c2") { st in try bind(st, 1, target); try stepToCompletion(st) }
            if !readOnly {
                try execute("PRAGMA c2.journal_mode=DELETE")
                try execute("PRAGMA c2.synchronous=FULL")
            }
            // Hash under a read snapshot, not a write reservation: the exact
            // scan is intentionally outside the <50 ms ingestion/write budget.
            let observedVersion = try companionVersion()
            do {
                let identity = try ledgerFileIdentity()
                let seal = try? withStatement("SELECT digest FROM c2.companion_seal WHERE id=1") { st in
                    try stepRow(st) ? columnText(st, 0) : nil
                }
                let recorded = try? withStatement("SELECT committed FROM c2.companion_identity WHERE id=1") { st in
                    try stepRow(st) ? columnText(st, 0) : nil
                }
                let identityEqual = recorded == identity && seal != nil
                // Do not hold a companion read lock while streaming main.
                // The surrounding version checks close this snapshot gap.
                try execute("BEGIN DEFERRED")
                var digest: String?
                if !identityEqual, UsageLedgerCompanion.claimFingerprint(path) {
                    let began = DispatchTime.now().uptimeNanoseconds
                    digest = try UsageLedgerCompanion.fingerprint(self)
                    UsageLedgerRollupControl.phaseTiming?("open-fingerprint", Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000)
                }
                let schemaValid = (try? UsageLedgerCompanion.schemaIsValid(self)) == true
                let integrityOK = (try? UsageLedgerCompanion.integrityOK(self, file: url.path)) == true
                try execute("COMMIT")
                guard try companionVersion() == observedVersion,
                      try ledgerFileIdentity() == identity else {
                    throw UsageLedgerError.invalidArgument("ledger changed during companion validation")
                }
                if force || (!identityEqual && (digest == nil || seal != digest)) || !schemaValid || !integrityOK {
                    if readOnly { try execute("DETACH c2"); return }
                    try companionWrite {
                        // Close the read-snapshot -> write-lock gap without a
                        // scan under the lock. Concurrent change isolates this open.
                        guard try companionVersion() == observedVersion,
                              try acknowledgeableLedgerIdentity() == identity else {
                            throw UsageLedgerError.invalidArgument("ledger changed before companion reset")
                        }
                        try resetCompanion()
                        try withStatement("INSERT INTO c2.companion_seal VALUES(1,?)") { st in try bind(st, 1, digest ?? "tracked:" + UUID().uuidString); try stepToCompletion(st) }
                        try withStatement("INSERT INTO c2.companion_identity VALUES(1,?,?)") { st in
                            try bind(st, 1, identity); try bind(st, 2, identity); try stepToCompletion(st)
                        }
                    }
                }
                if !readOnly, !identityEqual {
                    try companionWrite {
                        guard try companionVersion() == observedVersion,
                              try acknowledgeableLedgerIdentity() == identity else {
                            throw UsageLedgerError.invalidArgument("ledger changed before identity acknowledgement")
                        }
                        try withStatement("UPDATE c2.companion_identity SET committed=? WHERE id=1") { st in
                            try bind(st, 1, identity); try stepToCompletion(st)
                        }
                    }
                }
                // Keep the compared version, never silently acknowledge a write
                // racing after the last check by sampling a newer version here.
                companionValidatedVersion = observedVersion
            } catch { if !isAutocommitting { try? execute("ROLLBACK") }; throw error }
        } catch {
            try? execute("DETACH c2")
            if readOnly { return }
            // Corrupt caches are expendable, but never unlink a path which may
            // still have another SQLite connection. Fall back to an isolated
            // in-memory companion; next launch will retry the on-disk cache.
            try execute("ATTACH ':memory:' AS c2")
            try resetCompanion()
            companionValidatedVersion = try companionVersion()
        }
    }

    /// Short cache-only writes share the existing transaction timing seam but
    /// never invoke ingestion maintenance or put the fingerprint scan under a
    /// writer reservation.
    private func companionWrite(_ body: () throws -> Void) throws {
        let probe = UsageLedgerRollupControl.transactionTiming
        let began = DispatchTime.now().uptimeNanoseconds
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            let commit = DispatchTime.now().uptimeNanoseconds
            try execute("COMMIT")
            let end = DispatchTime.now().uptimeNanoseconds
            probe?(Double(end - began) / 1_000_000, 0, Double(end - commit) / 1_000_000)
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func resetCompanion() throws {
        let objects = try withStatement("SELECT type,name FROM c2.sqlite_master WHERE sql IS NOT NULL AND type IN ('table','view','trigger') ORDER BY CASE type WHEN 'trigger' THEN 0 WHEN 'view' THEN 1 ELSE 2 END") { st -> [(String, String)] in
            var result: [(String, String)] = []
            while try stepRow(st) { result.append((columnText(st, 0)!, columnText(st, 1)!)) }
            return result
        }
        for (type, name) in objects {
            try execute("DROP \(type) c2.\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\"")
        }
        try execute(UsageLedgerCompanion.sealSQL.replacingOccurrences(of: "CREATE TABLE ", with: "CREATE TABLE c2."))
        try execute(UsageLedgerCompanion.identitySQL.replacingOccurrences(of: "CREATE TABLE ", with: "CREATE TABLE c2."))
        rollupDependencyMemo = nil
    }

    /// TEMP triggers invalidate the seal in the same transaction as a main
    /// write. Never pay a full-table hash inside the bounded ingestion commit.
    func sealCompanionOnClose(checkpoint: Bool = false) {
        guard !isReadOnly, companionIsCurrent(), isAutocommitting,
              (try? publicationContentRevision()) != nil else { return }
        // Observe the checkpoint before acknowledging a clean close. An empty
        // WAL and its removal are equivalent; no unobserved last-close copy of
        // WAL pages may be mistaken for a foreign write on every launch.
        if checkpoint, let db = try? requireOpen() {
            // Closing a short-lived ingestion connection must not wait for a
            // long reader. A busy checkpoint leaves identity mismatch fail-closed.
            sqlite3_busy_timeout(db, 0)
            _ = sqlite3_wal_checkpoint_v2(db, "main", SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_busy_timeout(db, Int32(Self.busyTimeoutMilliseconds))
        }
        let clean = (try? withStatement("SELECT digest IS NOT NULL FROM c2.companion_seal WHERE id=1") { st in
            try stepRow(st) && columnInt64(st, 0) == 1
        }) == true
        let recorded = try? withStatement("SELECT committed FROM c2.companion_identity WHERE id=1") { st in
            try stepRow(st) ? columnText(st, 0) : nil
        }
        if clean, recorded == (try? ledgerFileIdentity()) { return }
        do {
            let observedVersion = try companionVersion()
            try companionWrite {
                guard companionIsCurrent(), try companionVersion() == observedVersion else { return }
                // The main RESERVED lock excludes foreign commits while this
                // post-commit observation is acknowledged in the companion.
                let identity = try acknowledgeableLedgerIdentity()
                try withStatement("UPDATE c2.companion_identity SET committed=? WHERE id=1") { st in
                    try bind(st, 1, identity); try stepToCompletion(st)
                }
                // A tracked write makes any previous content digest obsolete.
                // Never compare it against the new content after an external edit.
                if !clean {
                    try withStatement("UPDATE c2.companion_seal SET digest=? WHERE id=1") { st in
                        try bind(st, 1, "tracked:" + UUID().uuidString); try stepToCompletion(st)
                    }
                }
            }
        } catch { if !isAutocommitting { try? execute("ROLLBACK") } }
    }

    /// Remove objects written by earlier development heads. No released v7
    /// object is changed. Rebuild derived state rather than copying identity.
    func removeMainC2Objects() throws -> Bool {
        let legacy = try withStatement("SELECT EXISTS(SELECT 1 FROM main.sqlite_master WHERE name IN ('rollup_state','usage_publication_state','usage_fact_attribution_session') OR name LIKE 'publication_revision_%' OR name LIKE 'rollup_%' OR name LIKE 'usage_day_%' OR name='usage_week_state')") { st in
            _ = try stepRow(st); return columnInt64(st, 0) == 1
        }
        guard legacy else { return false }
        try inTransaction {
            let triggers = try withStatement("SELECT name FROM main.sqlite_master WHERE type='trigger' AND (name LIKE 'publication_revision_%' OR name LIKE 'rollup_%')") { st -> [String] in
                var result: [String] = []
                while try stepRow(st) { result.append(columnText(st, 0)!) }; return result
            }
            for name in triggers { try execute("DROP TRIGGER main.\"\(name)\"") }
            for name in UsageLedgerRollups.Table.allCases.map(\.rawValue) + ["rollup_state", "usage_day_state", "usage_week_state", "usage_rollup_attribution", "usage_publication_state"] {
                try execute("DROP TABLE IF EXISTS main.\(name)")
            }
            try execute("DROP INDEX IF EXISTS main.usage_fact_attribution_session")
        }
        return true
    }
}
