#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import SQLite3

/// The usage ledger: one private SQLite database owned by Visualizer.
///
/// Plan 2 exposes an EXPLICIT-PATH-ONLY API. There is no live-path default and
/// no path derived from caller content — the future live location is recorded in
/// `reservedLivePath` purely as documentation. Validation lives in
/// `UsageLedgerFact`/`UsageLedgerModels`; this type owns durability: private
/// permissions, WAL, a bounded busy timeout, transactional migrations, prepared
/// statements that always finalize, and typed failures instead of fallbacks.
public final class UsageLedgerStore {
    /// Bound for restoring project names/resolutions at open (bounded, but far
    /// above any real ledger; matches `AttributionWriteMemo.capacity`).
    static let projectMetadataRestoreLimit = 200_000
    var reconciledGitNames: Set<String> = []
    var reconciledGitResolutions: Set<String> = []
    /// #200: the repository records this store last read from or wrote to
    /// the ledger, so a later walk's time is saved only once it matters
    /// (`RepositoryIdentity.needsSaving`).
    var savedGitResolutions: [String: UsageProjectResolver.RepositoryIdentity] = [:]
    public static let currentSchemaVersion = UsageLedgerSchema.version
    public static let busyTimeoutMilliseconds = 2_000

    /// Documented future live location. Plan 2 NEVER opened it implicitly; Plan
    /// 3 wires it explicitly in `SessionScanner` (one place, expanded through the
    /// real home directory), and every other caller still passes an explicit
    /// path.
    public static let reservedLivePath = "~/" + VisualizerPaths.relativeDirectory + "/usage-ledger.db"

    /// Reason reported when a migration fault is injected in tests. Kept
    /// deterministic so callers can assert on the typed failure.
    public static let injectedMigrationFailureReason = "injected migration fault"

    /// Test-only fault seam: forces a migration step to fail so rollback can be
    /// proven. Production callers never pass it.
    public enum MigrationFaultInjection: Equatable, Sendable {
        case fail(version: Int)
        /// Fails step `version` INSIDE its transaction, after its statements
        /// ran and before the version is mirrored, so the rollback path runs.
        case failBeforeCommit(version: Int)
    }

    private var handle: OpaquePointer?
    /// #170: the active `withInterrupt` check, if any.
    private var interrupt: Unmanaged<UsageLedgerInterrupt>?
    private let lock = NSLock()
    private var liveStatementCount = 0
    private var repeatedStatements: [String: OpaquePointer]?
    private var savepointDepth = 0
    var weeklyMaterializationReady = false
    var weeklyPriceDefaults: UserDefaults = .standard
    /// Hash of the last-seen raw price preference bytes; rehashed only when they change.
    var weeklyPriceDigestMemo: (data: Data?, digest: String)?
    private var liftWindow: UsageLedgerLift.Window?
    /// #177 C1: the window of the TEMP lift `withLiftedWindow` holds on this
    /// connection, while it holds one.
    var activeLiftWindow: UsageLedgerLift.Window? {
        get { lock.lock(); defer { lock.unlock() }; return liftWindow }
        set { lock.lock(); liftWindow = newValue; lock.unlock() }
    }
    private var rollupRead: UsageLedgerRollupRead?
    /// #177 C2: what the active TEMP lift's read takes from the rollups.
    var activeRollupRead: UsageLedgerRollupRead? {
        get { lock.lock(); defer { lock.unlock() }; return rollupRead }
        set { lock.lock(); rollupRead = newValue; lock.unlock() }
    }
    /// #177 C2: this writable store created (or verified) the rollup tables.
    var rollupsReady = false
    var companionValidatedVersion: String?
    var companionReadOnly = false
    /// #190: the ledger file this connection opened, proven right after
    /// `sqlite3_open_v2`; nil (unbound) never reads or acknowledges an identity.
    private(set) var boundLedgerFile: UsageLedgerCompanion.BoundFile?
    var companionDirectory: SecureDirectory?
    var rollupFlushing = false
    /// Settings and ledger revisions under which the last scan found no
    /// stale rollup row. Process-wide per ledger path: every ingestion round
    /// opens a new store, and an idle round must not rescan the rows.
    var rollupDependencyMemo: String? {
        get { UsageLedgerRollupMemo.shared.value(databasePath) }
        set { UsageLedgerRollupMemo.shared.set(databasePath, newValue) }
    }
    /// Rollup units or chunks the last flush advanced (`maintainRollups`).
    var rollupStepsLastFlush = 0
    var rollupYieldedLastFlush = false
    /// #177 C2: runs READ-ONLY statements under a deadline: once `clock()`
    /// passes `limit` SQLite interrupts the running statement (a read-only
    /// one leaves the transaction alone). Never wrap a write: an interrupted
    /// write rolls the whole transaction back.
    func withReadDeadline<T>(limit: UInt64, clock: @escaping @Sendable () -> UInt64, _ body: () throws -> T) rethrows -> T {
        guard let database = handle else { return try body() }
        let box = Unmanaged.passRetained(UsageLedgerRollupDeadline(limit: limit, clock: clock))
        sqlite3_progress_handler(database, 1000, { context in
            guard let context else { return 0 }
            let deadline = Unmanaged<UsageLedgerRollupDeadline>.fromOpaque(context).takeUnretainedValue()
            return deadline.clock() >= deadline.limit ? 1 : 0
        }, box.toOpaque())
        defer {
            if let interrupt { Self.install(interrupt, on: database) } else { sqlite3_progress_handler(database, 0, nil, nil) }
            box.release()
        }
        return try body()
    }

    /// #170: runs `body` with SQLite interrupting any running statement once
    /// `cancelled()` is true (a web reader that hung up). For a read-only
    /// connection that is closed afterwards: an interrupted statement throws,
    /// and the caller then reports the cancellation.
    func withInterrupt<T>(when cancelled: @escaping () -> Bool, _ body: () throws -> T) rethrows -> T {
        guard let database = handle, interrupt == nil else { return try body() }
        let box = Unmanaged.passRetained(UsageLedgerInterrupt(cancelled))
        interrupt = box
        Self.install(box, on: database)
        defer { sqlite3_progress_handler(database, 0, nil, nil); interrupt = nil; box.release() }
        return try body()
    }

    private static func install(_ box: Unmanaged<UsageLedgerInterrupt>, on database: OpaquePointer) {
        sqlite3_progress_handler(database, 1000, { context in
            guard let context else { return 0 }
            return Unmanaged<UsageLedgerInterrupt>.fromOpaque(context).takeUnretainedValue().cancelled() ? 1 : 0
        }, box.toOpaque())
    }
    private let databasePath: String
    /// The ledger file this store opened (for in-memory skip caches).
    public var path: String { databasePath }

    /// True only for a store created by `openReadOnly(path:)` (Plan 12).
    ///
    /// A read-only store never creates the database, its directory, its WAL
    /// sidecars or its private artifacts, never migrates, never records a
    /// pricing snapshot, and never sets a connection pragma that writes to the
    /// file. Its connection is `SQLITE_OPEN_READONLY` with `query_only` set, so
    /// SQLite refuses a write even if a code path asks for one; the typed guard
    /// below turns that into a `UsageLedgerError` instead of a driver error.
    public private(set) var isReadOnly: Bool = false

    public init(path: String, migrationFaultInjection: MigrationFaultInjection? = nil, selfHostedDefaults: UserDefaults = .standard) throws {
        guard !path.isEmpty else { throw UsageLedgerError.invalidArgument("empty ledger path") }
        let url = URL(fileURLWithPath: path)
        guard !url.pathComponents.contains("..") else {
            throw UsageLedgerError.invalidArgument("ledger path must not traverse (..)")
        }
        let parent = url.deletingLastPathComponent()
        do {
            try SecureAtomicFileWriter.ensurePrivateDirectory(at: parent)
        } catch {
            throw UsageLedgerError.unavailableDirectory(path: parent.path)
        }

        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw UsageLedgerError.invalidArgument("ledger path names a directory")
            }
            let mode = Self.posixMode(url.path) ?? 0
            guard mode == 0o600 else {
                throw UsageLedgerError.insecurePermissions(path: url.path, mode: mode)
            }
        } else {
            // Create owner-only BEFORE SQLite can create the file with the
            // process umask; SQLite then adopts 0600 for WAL and SHM too.
            let descriptor = open(url.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
            guard descriptor >= 0 else {
                throw UsageLedgerError.unavailableDirectory(path: parent.path)
            }
            Darwin.close(descriptor)
            let mode = Self.posixMode(url.path) ?? 0
            guard mode == 0o600 else {
                throw UsageLedgerError.insecurePermissions(path: url.path, mode: mode)
            }
        }

        let safeParent = try SecureDirectory(parent)
        _ = try safeParent.regular(url.lastPathComponent)
        for suffix in ["-wal", "-shm", "-journal"] { _ = try safeParent.regular(url.lastPathComponent + suffix) }
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_URI
        guard sqlite3_open_v2(SecureDirectory.sqlitePath(url), &opened, flags, nil) == SQLITE_OK, let database = opened else {
            if let opened { sqlite3_close(opened) }
            throw UsageLedgerError.unavailableDirectory(path: url.path)
        }
        handle = database
        databasePath = url.path
        weeklyPriceDefaults = selfHostedDefaults
        boundLedgerFile = UsageLedgerCompanion.bind(database, path: url.path)

        do {
            try UsagePricingResolution.register(on: database, defaults: selfHostedDefaults)
            try UsageLedgerRollups.register(on: database, defaults: selfHostedDefaults)
            // #177 C2: lifted facts of a rollup build or read stay in memory.
            try execute("PRAGMA temp_store = MEMORY;")
            try applyConnectionPragmas()
            let schemaChanged = try userVersion() != UsageLedgerSchema.version
            try migrateIfNeeded(faultInjection: migrationFaultInjection)
            // Round 4: the additive hourly tables (outside the numbered
            // migrations, see `UsageLedgerHourly`).
            try ensureHourlyTables(nowMs: Self.currentMilliseconds())
            let legacyC2 = try removeMainC2Objects()
            try openCompanion(readOnly: false, force: schemaChanged || legacyC2)
            try ensureRollups()
            try ensureContentRevision(force: schemaChanged || legacyC2, connectionOpen: true)
            // Initialization tracks inputs but never performs hidden C2 rebuilds.
            rollupsReady = false
            try recordPricingSnapshot(PricingProvenance.current)
            try ensureWeeklyMaterialization()
            // One attribution-only boundary for pre-Git-only cwd labels. Keep
            // source rows/revisions and all measurement columns untouched.
            if try metadataValue(forKey: "git_only_project_cutoff_v1") == nil {
                let cutoff = try withStatement("SELECT coalesce(max(fact_id),0) FROM usage_fact") { statement -> Int64 in
                    _ = try stepRow(statement); return columnInt64(statement, 0) ?? 0
                }
                try writeMetadata(key: "git_only_project_cutoff_v1", value: String(cutoff))
            }
            // #150: ALL stored names and resolutions, not the default first
            // 1000. A ledger holding more (the Mini's holds ~13k) left the
            // rest out of `reconciled…`, so the resolver never matched them
            // and `reconcileProjectNames` rewrote every name and resolution on
            // every ingest round (each round opens a fresh store).
            for (_, name) in try metadataValues(withPrefix: "git_project.", limit: Self.projectMetadataRestoreLimit) {
                UsageProjectResolver.shared.registerGitProject(name)
                reconciledGitNames.insert(name)
            }
            // `metadataValues(withPrefix:)` already returns the key WITHOUT the
            // prefix (it is the resolver's own path key). Dropping the prefix
            // length again cut the first 15 characters off every key, so the
            // restored keys never matched the resolver's, `reconcileProjectNames`
            // ran and rewrote every row (bumping the content revision) on each
            // apply, and mangled keys were persisted. Rows written by that bug
            // do not start with the path-key dimension and are not restored.
            var restored: [String: UsageProjectResolver.RepositoryIdentity] = [:]
            let decoder = JSONDecoder()
            for (pathKey, value) in try metadataValues(withPrefix: "git_resolution.", limit: Self.projectMetadataRestoreLimit) {
                guard pathKey.hasPrefix("git-path-"),
                      let identity = try? decoder.decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(value.utf8)) else { continue }
                restored[pathKey] = identity; reconciledGitResolutions.insert(pathKey)
            }
            // One call: each restore that learns something drops the
            // resolver's raw-path answers, which must not happen per row.
            UsageProjectResolver.shared.restoreRecordedRepositories(restored)
            savedGitResolutions = restored
            UsageProjectResolver.shared.rememberDisplayNames(try projectAliases().values)
            if !restored.isEmpty, try metadataValue(forKey: "project_alias_version") == nil {
                try inTransaction {
                    try reconcileProjectAliases(using: restored)
                    try writeMetadata(key: "project_alias_version", value: "1")
                }
            }
            // #205: once per ledger, the names that are no verified
            // repository leave the project lists (counts kept, no rewrite).
            if try metadataValue(forKey: UsageProjectNamesRepair.progressKey) == nil {
                try inTransaction { try repairProjectNamesOnce(using: restored) }
            }
            // #185: a record the restore learned more about is saved again.
            // #200: so is one a walk in this process changed since it was
            // saved; a later walk's time alone waits for a round that writes
            // usage anyway (`applyFactsInOpenTransaction`).
            let known = UsageProjectResolver.shared.recordedRepositories
            for (pathKey, identity) in restored where !identity.sameRecord(known[pathKey]) { reconciledGitResolutions.remove(pathKey) }
            rollupsReady = true
            try ensurePrivateArtifacts()
        } catch {
            closeHandle()
            throw error
        }
    }

    deinit {
        closeHandle()
    }

    // MARK: - Plan 12: the read-only open

    /// Opens an EXISTING ledger for reading only.
    ///
    /// This is the only entry point the read-only usage queries (`visualizer
    /// usage`, `series`, `reports`) may use. It is deliberately not
    /// `init(path:)` with a flag: the write path is not reachable from here at
    /// all, so "a query never invokes the read-write initializer" is a
    /// property of the source, not of a caller's discipline.
    ///
    /// What it refuses to do, in order:
    ///
    /// * an empty or traversing path;
    /// * a path that does not exist, or names a directory — the ledger is
    ///   `unavailable`, never an empty result, and **no** database, WAL or SHM
    ///   file is created to find that out;
    /// * a database whose mode is not owner-only;
    /// * a database SQLite cannot read at all.
    ///
    /// A WAL-mode database whose `-wal` sidecar is absent cannot be opened by a
    /// read-only connection, because the wal-index would have to be created.
    /// That exact case — and only that case — retries once with SQLite's
    /// `immutable=1` URI, which reads the checkpointed file directly and creates
    /// nothing. `immutable=1` is never used while a non-empty `-wal` exists,
    /// because it would silently read stale data.
    public static func openReadOnly(path: String, selfHostedDefaults: UserDefaults = .standard) throws -> UsageLedgerStore {
        try UsageLedgerStore(readOnlyPath: path, selfHostedDefaults: selfHostedDefaults)
    }

    private init(readOnlyPath path: String, selfHostedDefaults: UserDefaults) throws {
        guard !path.isEmpty else { throw UsageLedgerError.invalidArgument("empty ledger path") }
        let url = URL(fileURLWithPath: path)
        guard !url.pathComponents.contains("..") else {
            throw UsageLedgerError.invalidArgument("ledger path must not traverse (..)")
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw UsageLedgerError.readOnlyUnavailable(reason: "ledger_missing")
        }
        let mode = Self.posixMode(url.path) ?? 0
        guard mode == 0o600 else {
            throw UsageLedgerError.insecurePermissions(path: url.path, mode: mode)
        }

        let walBytes = (try? FileManager.default.attributesOfItem(atPath: url.path + "-wal"))?[.size] as? Int
        let walSidecarIsUsable = (walBytes ?? 0) > 0

        // `immutable=1` only when the wal-index is not needed; the plain form is
        // always the fallback, so a database that is readable the ordinary way
        // is read the ordinary way.
        let normalizedPath = SecureDirectory.sqlitePath(url)
        var opened = Self.readOnlyHandle(path: normalizedPath, immutable: !walSidecarIsUsable)
        if opened == nil { opened = Self.readOnlyHandle(path: normalizedPath, immutable: false) }
        guard let database = opened else {
            throw UsageLedgerError.readOnlyUnavailable(reason: "ledger_unreadable")
        }

        handle = database
        databasePath = url.path
        weeklyPriceDefaults = selfHostedDefaults
        boundLedgerFile = UsageLedgerCompanion.bind(database, path: url.path)
        sqlite3_busy_timeout(database, Int32(Self.busyTimeoutMilliseconds))
        try AccountingCalendar.configuration.pin(metadataValue(forKey: UsageLedgerSchema.accountingZoneKey))
        try UsagePricingResolution.register(on: database, defaults: selfHostedDefaults)
        try UsageLedgerRollups.register(on: database, defaults: selfHostedDefaults)
        // #177 C1: TEMP data of this connection (the lifted facts of a read,
        // sorts) stays in memory and never reaches a temporary file.
        try execute("PRAGMA temp_store = MEMORY;")
        try openCompanion(readOnly: true)
        if companionIsCurrent() {
            do {
                for sql in UsageLedgerRollups.triggerStatements { try execute(sql) }
                for sql in try UsageLedgerContentRevision.statements(self) { try execute(sql) }
            } catch {
                companionValidatedVersion = nil
            }
        }
        // Connection-scoped, and it writes nothing to the file. It is the second
        // half of the lock: SQLite refuses a write from this connection even if
        // a statement is prepared that would otherwise succeed.
        try execute("PRAGMA query_only = 1;")
        isReadOnly = true
        for (_, name) in try metadataValues(withPrefix: "git_project.") { UsageProjectResolver.shared.registerGitProject(name) }
        UsageProjectResolver.shared.rememberDisplayNames(try projectAliases().values)
    }

    /// One attempt at a read-only connection, verified by an actual read. A
    /// handle that opens but cannot be read is not a usable handle.
    private static func readOnlyHandle(path: String, immutable: Bool) -> OpaquePointer? {
        var opened: OpaquePointer?
        let target = immutable
            ? "file:" + sqliteURIPath(path) + "?mode=ro&immutable=1"
            : path
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(target, &opened, flags, nil) == SQLITE_OK, let database = opened else {
            if let opened { sqlite3_close_v2(opened) }
            return nil
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT count(*) FROM ledger_metadata;", -1, &statement, nil) == SQLITE_OK,
              let prepared = statement else {
            if let statement { sqlite3_finalize(statement) }
            sqlite3_close_v2(database)
            return nil
        }
        defer { sqlite3_finalize(prepared) }
        guard sqlite3_step(prepared) == SQLITE_ROW else {
            sqlite3_close_v2(database)
            return nil
        }
        return database
    }

    /// Percent-encodes a filesystem path for SQLite's URI filename form. Only
    /// unreserved bytes and `/` survive; everything else is escaped, so a space,
    /// a `?` or a `%` in a temp directory cannot change which file is opened.
    static func sqliteURIPath(_ path: String) -> String {
        var out = ""
        for byte in path.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x7E || byte == 0x2F
            if isUnreserved, let scalar = UnicodeScalar(UInt32(byte)) {
                out.unicodeScalars.append(scalar)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// Live prepared statements. Every statement finalizes on every path, so
    /// this is 0 whenever the store is idle.
    public var openPreparedStatementCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return liveStatementCount
    }

    public func close() {
        closeHandle()
    }

    private func closeHandle() {
        guard let database = handle else { return }
        sealCompanionOnClose(checkpoint: true)
        handle = nil
        sqlite3_close_v2(database)
    }

    // MARK: - Introspection

    public func schemaVersion() throws -> Int {
        try userVersion()
    }

    public func metadataValue(forKey key: String) throws -> String? {
        try queryText("SELECT value FROM ledger_metadata WHERE key = ?;") { statement in
            try self.bind(statement, 1, key)
        }
    }

    /// Read-back of the connection pragmas this ledger guarantees. Only the
    /// documented set is readable, so no SQL text can be smuggled in.
    public func pragmaValue(_ name: String) throws -> String? {
        switch name {
        case "journal_mode":
            return try queryText("PRAGMA journal_mode;")
        case "synchronous":
            return try queryText("PRAGMA synchronous;")
        case "foreign_keys":
            return try queryText("PRAGMA foreign_keys;")
        case "busy_timeout":
            return try queryText("PRAGMA busy_timeout;")
        case "query_only":
            // Plan 12: the read-only open's second lock. Exposed here because it
            // is part of that open's documented contract, so the claim is read
            // back from the connection rather than merely asserted. On a
            // read-write store it reads "0", which is the honest answer.
            return try queryText("PRAGMA query_only;")
        default:
            throw UsageLedgerError.invalidArgument("unsupported pragma readback: \(name)")
        }
    }

    // MARK: - Identity

    /// Registers (or re-verifies) the caller-supplied, non-secret installation
    /// identity. The same installation id may never silently change its machine.
    public func registerInstallation(installationID: String, machineID: String, createdAtMs: Int64) throws {
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(machineID, field: "machine_id", required: true)
        guard createdAtMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "created_at_ms") }
        _ = try requireOpen()

        try inTransaction {
            try withStatement(
                "INSERT INTO installation (installation_id, machine_id, created_at_ms) VALUES (?, ?, ?) "
                    + "ON CONFLICT(installation_id) DO NOTHING;"
            ) { statement in
                try self.bind(statement, 1, installationID)
                try self.bind(statement, 2, machineID)
                try self.bindInt64(statement, 3, createdAtMs)
                try stepToCompletion(statement)
            }
            let stored = try queryText("SELECT machine_id FROM installation WHERE installation_id = ?;") { statement in
                try self.bind(statement, 1, installationID)
            }
            guard stored == machineID else {
                throw UsageLedgerError.revisionConflict(identity: installationID)
            }
        }
        try ensurePrivateArtifacts()
    }

    // MARK: - Migrations

    private func migrateIfNeeded(faultInjection: MigrationFaultInjection?) throws {
        let current = try userVersion()
        guard current <= UsageLedgerSchema.version else {
            throw UsageLedgerError.unsupportedSchemaVersion(
                found: current,
                supported: UsageLedgerSchema.version
            )
        }

        // Every shipped v1+ ledger recorded a zone. Without it there is no
        // safe way to interpret existing period keys; do not guess or re-key.
        let configuration = AccountingCalendar.configuration
        if current > 0 {
            try configuration.pin(metadataValue(forKey: UsageLedgerSchema.accountingZoneKey))
        }

        for migration in UsageLedgerSchema.migrations where migration.version > current {
            if case .fail(let version) = faultInjection, version == migration.version {
                throw UsageLedgerError.migrationFailed(
                    version: version,
                    reason: Self.injectedMigrationFailureReason
                )
            }
            do {
                let mirror: () throws -> Void = {
                    if case .failBeforeCommit(let version) = faultInjection, version == migration.version {
                        throw UsageLedgerError.invalidArgument(Self.injectedMigrationFailureReason)
                    }
                    var metadata = migration.mirroredMetadata
                    if migration.version == 1 {
                        metadata.append((UsageLedgerSchema.accountingZoneKey, configuration.machineZone.identifier))
                    }
                    for entry in metadata {
                        try self.withStatement(
                            "INSERT OR REPLACE INTO ledger_metadata (key, value) VALUES (?, ?);"
                        ) { statement in
                            try self.bind(statement, 1, entry.key)
                            try self.bind(statement, 2, entry.value)
                            try self.stepToCompletion(statement)
                        }
                    }
                    try self.setUserVersion(migration.version)
                }
                if migration.rebuildsFactTable {
                    try rebuildFactTable(mirror: mirror)
                } else {
                    try inTransaction {
                        for statement in migration.statements {
                            try execute(statement)
                        }
                        if migration.version == 5 { try migrateProjectAttribution() }
                        if migration.version == 6 { try migrateNonProjectAttribution() }
                        try mirror()
                    }
                }
                // After the first schema transaction commits, before any
                // subsequent migration or derived rollup can use the zone.
                if migration.version == 1 {
                    try configuration.pin(metadataValue(forKey: UsageLedgerSchema.accountingZoneKey))
                }
            } catch {
                throw UsageLedgerError.migrationFailed(version: migration.version, reason: "\(error)")
            }
        }
    }

    /// v8 (#5): rebuilds `usage_fact` (`UsageLedgerSchema.factTableRebuildStatements`).
    ///
    /// `foreign_keys` goes OFF before BEGIN, because the pragma is a no-op
    /// inside a transaction and dropping the old table with it on would
    /// cascade-delete every `usage_money` row. It goes back ON after COMMIT
    /// and after ROLLBACK, and is read back both times. Inside the one
    /// transaction, including the version mirror, the fact and money row
    /// counts must be unchanged, `foreign_key_check` must be empty and the
    /// database must pass `integrity_check`. Any failure rolls the whole
    /// step back, so the file stays at v7 with every row.
    private func rebuildFactTable(mirror: () throws -> Void) throws {
        let database = try requireOpen()
        guard sqlite3_get_autocommit(database) != 0 else {
            throw UsageLedgerError.invalidArgument("the usage_fact rebuild must start outside a transaction")
        }
        try execute("PRAGMA foreign_keys=OFF;")
        let outcome = Result<Void, Error> {
            guard try queryText("PRAGMA foreign_keys;") == "0" else {
                throw UsageLedgerError.invalidArgument("foreign keys did not turn off for the usage_fact rebuild")
            }
            try inTransaction {
                let temporary = try schemaObjects(UsageLedgerSchema.temporaryObjectsQuery)
                guard !temporary.contains(where: { UsageLedgerSchema.namesFactTable($0.sql) }) else {
                    throw UsageLedgerError.invalidArgument("a temporary object names usage_fact")
                }
                guard try queryText("SELECT group_concat(name) FROM pragma_table_xinfo('usage_fact')") ==
                        UsageLedgerSchema.factColumns.joined(separator: ",") else {
                    throw UsageLedgerError.invalidArgument("unexpected usage_fact columns")
                }
                let counts = "SELECT (SELECT count(*) FROM usage_fact) || '|' || (SELECT count(*) FROM usage_money);"
                let before = try queryText(counts)
                let schema = try schemaObjects(UsageLedgerSchema.schemaObjectsQuery)
                for statement in try UsageLedgerSchema.factTableRebuildStatements(schema: schema) {
                    try execute(statement)
                }
                try mirror()
                guard try queryText(counts) == before else {
                    throw UsageLedgerError.invalidArgument("the usage_fact rebuild changed the row counts")
                }
                guard try queryText("PRAGMA foreign_key_check;") == nil else {
                    throw UsageLedgerError.invalidArgument("the usage_fact rebuild left a broken reference")
                }
                guard try queryText("PRAGMA integrity_check;") == "ok" else {
                    throw UsageLedgerError.invalidArgument("the rebuilt usage_fact failed its integrity check")
                }
            }
        }
        let restored = Result<Void, Error> {
            try execute("PRAGMA foreign_keys=ON;")
            guard try queryText("PRAGMA foreign_keys;") == "1" else {
                throw UsageLedgerError.invalidArgument("foreign keys did not turn back on after the usage_fact rebuild")
            }
        }
        Self.factRebuildEnded?((try? queryText("PRAGMA foreign_keys;")) ?? nil)
        try restored.get()
        try outcome.get()
    }

    /// Test seam (#5): told the `foreign_keys` value read back once the v8
    /// rebuild has ended, committed or rolled back. Nil in production.
    @TaskLocal static var factRebuildEnded: (@Sendable (String?) -> Void)?

    /// `sqlite_master` rows for the v8 rebuild.
    private func schemaObjects(_ sql: String) throws -> [UsageLedgerSchema.SchemaObject] {
        try withStatement(sql) { statement -> [UsageLedgerSchema.SchemaObject] in
            var objects: [UsageLedgerSchema.SchemaObject] = []
            while try stepRow(statement) {
                objects.append(UsageLedgerSchema.SchemaObject(
                    type: columnText(statement, 0) ?? "", name: columnText(statement, 1) ?? "",
                    tableName: columnText(statement, 2) ?? "", sql: columnText(statement, 3)))
            }
            return objects
        }
    }

    private func userVersion() throws -> Int {
        let value = try queryText("PRAGMA user_version;")
        return Int(value ?? "0") ?? 0
    }

    private func setUserVersion(_ version: Int) throws {
        // The version is a Plan 2 constant, never caller text.
        guard UsageLedgerSchema.migrations.contains(where: { $0.version == version }) else {
            throw UsageLedgerError.invalidArgument("unknown schema version \(version)")
        }
        try execute("PRAGMA user_version = \(version);")
    }

    // MARK: - Durability

    private func applyConnectionPragmas() throws {
        guard let database = handle else { throw UsageLedgerError.notOpen }
        sqlite3_busy_timeout(database, Int32(Self.busyTimeoutMilliseconds))
        let mode = try queryText("PRAGMA journal_mode=WAL;")
        guard mode?.lowercased() == "wal" else {
            throw UsageLedgerError.invalidArgument("WAL journal mode unavailable (\(mode ?? "nil"))")
        }
        try execute("PRAGMA synchronous=NORMAL;")
        try execute("PRAGMA foreign_keys=ON;")
    }

    /// Verifies (and if necessary repairs) owner-only modes on the database and
    /// its WAL sidecars once a write has created them.
    func ensurePrivateArtifacts() throws {
        let companionURL = UsageLedgerCompanion.url(for: URL(fileURLWithPath: path))
        let companion = try companionDirectory?.sqlitePath(companionURL.lastPathComponent) ?? companionURL.path
        for path in [databasePath, companion].flatMap({ [$0, $0 + "-wal", $0 + "-shm", $0 + "-journal"] }) {
            guard let mode = Self.posixMode(path) else { continue }
            if mode == 0o600 { continue }
            guard chmod(path, 0o600) == 0, Self.posixMode(path) == 0o600 else {
                throw UsageLedgerError.insecurePermissions(path: path, mode: mode)
            }
        }
    }

    /// Wall-clock milliseconds. Only ever used for audit stamps, never for
    /// period keys (those come from the accounting calendar).
    static func currentMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    static func posixMode(_ path: String) -> Int? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Int(info.st_mode & 0o777)
    }

    /// Clear accounting facts without unlinking a live SQLite database or its WAL.
    /// Keep source cursors and import receipts so old source logs are not replayed
    /// immediately after the user clears history. The next new ingestion remains live.
    public func clearUsageHistory() throws {
        try inTransaction {
            try execute("DELETE FROM usage_money;")
            try execute("DELETE FROM usage_fact;")
            try execute("DELETE FROM subscription_fee;")
            try execute("DELETE FROM coverage_event;")
            // Round 4: the hours are derived from the facts, so they go too.
            try execute("DELETE FROM usage_hour;")
            try execute("DELETE FROM usage_hour_key;")
            try clearRollups()
        }
        if isAutocommitting {
            try? UsageHistoryPublication.requestImmediate(fileURL: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(UsageHistoryDocument.fileName))
        }
    }

    // MARK: - Statement plumbing (static SQL only)

    static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    @discardableResult
    func requireOpen() throws -> OpaquePointer {
        guard let database = handle else { throw UsageLedgerError.notOpen }
        return database
    }

    /// Runs `body` inside one write transaction that every nested
    /// `inTransaction` joins as a savepoint (1.5.14). One ingestion round used
    /// to commit ~40 times, once or twice per profile; each commit rewrote the
    /// same index pages into the WAL. A failing nested step still rolls back
    /// only its own savepoint, so per-profile isolation is unchanged.
    public func batched<T>(_ body: () throws -> T) throws -> T {
        try inTransaction(body)
    }

    /// #150: true when no transaction is open on this connection, so a write
    /// that just returned has committed on its own (not as a savepoint a
    /// caller's transaction could still roll back).
    var isAutocommitting: Bool {
        guard let database = handle else { return false }
        return sqlite3_get_autocommit(database) != 0
    }

    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        if let database = handle, sqlite3_get_autocommit(database) == 0 {
            savepointDepth += 1
            let name = "nested\(savepointDepth)"
            defer { savepointDepth -= 1 }
            try execute("SAVEPOINT \(name);")
            do {
                let value = try body()
                try flushWeeklyMaterialization()
                try execute("RELEASE \(name);")
                return value
            } catch {
                _ = try? execute("ROLLBACK TO \(name);")
                _ = try? execute("RELEASE \(name);")
                throw error
            }
        }
        SettledWork.shared.add(.ledgerWriteTransactions)
        let probe = UsageLedgerRollupControl.transactionTiming
        let started = probe == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        try execute("BEGIN IMMEDIATE;")
        do {
            let value = try body()
            try flushWeeklyMaterialization()
            // #177 C2: bounded rollup work with the facts; never fails them.
            let flushStart = probe == nil ? 0 : DispatchTime.now().uptimeNanoseconds
            flushRollups()
            let commitStart = probe == nil ? 0 : DispatchTime.now().uptimeNanoseconds
            try execute("COMMIT;")
            sealCompanionOnClose()
            if let probe {
                let end = DispatchTime.now().uptimeNanoseconds
                probe(Double(end - started) / 1_000_000, Double(commitStart - flushStart) / 1_000_000, Double(end - commitStart) / 1_000_000)
            }
            return value
        } catch {
            _ = try? execute("ROLLBACK;")
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        let database = try requireOpen()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let prepared = statement else {
            if let statement { sqlite3_finalize(statement) }
            throw UsageLedgerError.sqlite(
                code: sqlite3_errcode(database),
                message: String(cString: sqlite3_errmsg(database))
            )
        }
        lock.lock()
        liveStatementCount += 1
        lock.unlock()
        return prepared
    }

    private func finalize(_ statement: OpaquePointer) {
        sqlite3_finalize(statement)
        lock.lock()
        liveStatementCount -= 1
        lock.unlock()
    }

    /// #220. Only for loops over a fixed set of parameterized statements.
    /// Keep handles on this connection for the duration of that loop, never
    /// across transactions, schema changes, or a return to the caller.
    func withRepeatedStatements<T>(_ body: () throws -> T) rethrows -> T {
        let outer = repeatedStatements
        repeatedStatements = [:]
        defer {
            repeatedStatements?.values.forEach(finalize)
            repeatedStatements = outer
        }
        return try body()
    }

    func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        let timing = UsageLedgerRollupControl.phaseTiming
        let began = timing == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        defer {
            if let timing {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
                if ms > 1 {
                    let word = String(sql.prefix { !$0.isWhitespace }).uppercased()
                    let verb = ["SELECT","WITH","INSERT","UPDATE","DELETE","CREATE","DROP","BEGIN","COMMIT","SAVEPOINT","RELEASE","ROLLBACK","PRAGMA","ALTER"].contains(word) ? word : "other"
                    timing("SQL " + verb + " bytes=" + String(sql.utf8.count) + " sha256=" + CLILedgerText.sha256Hex(sql), ms)
                }
            }
        }
        // An active statement cannot be reused by a nested query.
        let statement = try repeatedStatements?.removeValue(forKey: sql) ?? prepare(sql)
        defer {
            if repeatedStatements != nil, repeatedStatements?[sql] == nil,
               sqlite3_reset(statement) == SQLITE_OK, sqlite3_clear_bindings(statement) == SQLITE_OK {
                repeatedStatements?[sql] = statement
            } else {
                finalize(statement)
            }
        }
        return try body(statement)
    }

    func execute(_ sql: String) throws {
        try requireWritable()
        try withStatement(sql) { statement in
            try stepToCompletion(statement)
        }
    }

    /// The single write gate. Every mutating statement in this type funnels
    /// through `execute(_:)`, so a store opened by `openReadOnly(path:)` refuses
    /// a write here — typed, and before SQLite is asked.
    func requireWritable() throws {
        guard !isReadOnly else { throw UsageLedgerError.readOnlyStore }
    }

    func stepToCompletion(_ statement: OpaquePointer) throws {
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else {
                let database = try requireOpen()
                throw UsageLedgerError.sqlite(
                    code: sqlite3_errcode(database),
                    message: String(cString: sqlite3_errmsg(database))
                )
            }
        }
    }

    func bind(_ statement: OpaquePointer, _ index: Int32, _ value: String?) throws {
        let result: Int32
        if let value {
            result = sqlite3_bind_text(statement, index, value, -1, Self.transientDestructor)
        } else {
            result = sqlite3_bind_null(statement, index)
        }
        try requireBinding(result)
    }

    func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Int64?) throws {
        let result: Int32
        if let value {
            result = sqlite3_bind_int64(statement, index, value)
        } else {
            result = sqlite3_bind_null(statement, index)
        }
        try requireBinding(result)
    }

    func bindInt64(_ statement: OpaquePointer, _ index: Int32, _ value: Int64) throws {
        try requireBinding(sqlite3_bind_int64(statement, index, value))
    }

    /// Binds an ordered parameter list produced by the query engine.
    func bindAll(_ statement: OpaquePointer, _ bindings: [UsageLedgerBinding]) throws {
        for (offset, binding) in bindings.enumerated() {
            switch binding {
            case .text(let value):
                try bind(statement, Int32(offset + 1), value)
            case .int64(let value):
                try bind(statement, Int32(offset + 1), value)
            }
        }
    }

    func bindInt(_ statement: OpaquePointer, _ index: Int32, _ value: Int) throws {
        try requireBinding(sqlite3_bind_int(statement, index, Int32(clamping: value)))
    }

    private func requireBinding(_ result: Int32) throws {
        guard result == SQLITE_OK else {
            let database = try requireOpen()
            throw UsageLedgerError.sqlite(
                code: sqlite3_errcode(database),
                message: String(cString: sqlite3_errmsg(database))
            )
        }
    }

    func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let raw = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: raw)
    }

    func columnInt64(_ statement: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, index)
    }

    func columnIsNull(_ statement: OpaquePointer, _ index: Int32) -> Bool {
        sqlite3_column_type(statement, index) == SQLITE_NULL
    }

    func stepRow(_ statement: OpaquePointer) throws -> Bool {
        let result = sqlite3_step(statement)
        if result == SQLITE_ROW { return true }
        if result == SQLITE_DONE { return false }
        let database = try requireOpen()
        throw UsageLedgerError.sqlite(
            code: sqlite3_errcode(database),
            message: String(cString: sqlite3_errmsg(database))
        )
    }

    func queryText(
        _ sql: String,
        bind bindings: ((OpaquePointer) throws -> Void)? = nil
    ) throws -> String? {
        try withStatement(sql) { statement in
            if let bindings { try bindings(statement) }
            guard try stepRow(statement) else { return nil }
            return columnText(statement, 0)
        }
    }
}


// MARK: - Idempotent writes (Plan 2, Task 3)

extension UsageLedgerStore {
    /// Applies one batch of facts, and optionally the cumulative-source
    /// baseline that produced them, inside ONE transaction.
    ///
    /// Ordering of the whole batch is contract:
    /// 1. every fact is validated in memory (nothing touches SQLite on failure),
    /// 2. every referenced installation must be registered,
    /// 3. facts upsert under monotonic-revision rules,
    /// 4. the cursor advances with the same monotonic-revision rules.
    /// A failure at any point rolls the entire batch back, so a crash can never
    /// advance a baseline without the facts it describes.
    public func apply(
        facts: [UsageLedgerFact],
        cursor: UsageLedgerCursorUpdate? = nil
    ) throws -> UsageLedgerApplyResult {
        let result = try apply(facts: facts, cursors: cursor.map { [$0] } ?? [])
        return UsageLedgerApplyResult(
            outcomes: result.outcomes,
            cursorOutcome: result.cursorOutcomes.first
        )
    }

    /// The multi-baseline form of `apply(facts:cursor:)`.
    ///
    /// Plan 3's ingestion commits ONE PROFILE per call, and a profile owns a
    /// baseline per full source key — hundreds of individual
    /// (profile, session, model, provider, base-url, mode, task) keys. Committing
    /// them one at a time would break the plan's per-profile atomicity: a crash
    /// between two cursors could leave part of a profile advanced and part not.
    /// Every fact and every baseline therefore still commits inside ONE
    /// transaction, with the same validation order as the single-cursor form.
    @discardableResult
    public func apply(
        facts: [UsageLedgerFact],
        cursors: [UsageLedgerCursorUpdate]
    ) throws -> (
        outcomes: [UsageLedgerFactOutcome],
        cursorOutcomes: [UsageLedgerCursorOutcome]
    ) {
        let result = try apply(facts: facts, cursors: cursors, coverageEvents: [])
        return (outcomes: result.outcomes, cursorOutcomes: result.cursorOutcomes)
    }

    /// The FULL form: facts, baselines AND typed coverage notices in ONE
    /// transaction.
    ///
    /// A crossed-midnight gap advances its baseline without publishing a fact,
    /// so the coverage notice that describes the unattributed amount has to
    /// commit with exactly that baseline. Splitting the two would let a crash
    /// advance a baseline past usage whose lower-bound evidence was never
    /// written, which is the one thing the coverage table exists to prevent.
    ///
    /// Round 4: `hours` places each fact's growth in the hourly table in the
    /// SAME transaction, and only for facts this batch actually advanced
    /// (`UsageLedgerHourly`).
    @discardableResult
    public func apply(
        facts: [UsageLedgerFact],
        cursors: [UsageLedgerCursorUpdate],
        coverageEvents: [UsageLedgerCoverageEvent],
        hours: UsageLedgerHourly.Placement = .none
    ) throws -> (
        outcomes: [UsageLedgerFactOutcome],
        cursorOutcomes: [UsageLedgerCursorOutcome],
        coverageOutcomes: [UsageLedgerCoverageOutcome]
    ) {
        try apply(facts: facts, cursors: cursors, coverageEvents: coverageEvents, hours: hours, t3Launch: nil)
    }

    /// The launch evidence and its cursor must advance together. An
    /// interrupted first import cannot strand the only session_meta line.
    func apply(
        facts: [UsageLedgerFact],
        cursors: [UsageLedgerCursorUpdate],
        coverageEvents: [UsageLedgerCoverageEvent],
        hours: UsageLedgerHourly.Placement,
        t3Launch: (installation: String, file: CLILedgerSourceFile)?
    ) throws -> (
        outcomes: [UsageLedgerFactOutcome],
        cursorOutcomes: [UsageLedgerCursorOutcome],
        coverageOutcomes: [UsageLedgerCoverageOutcome]
    ) {
        _ = try requireOpen()
        for fact in facts {
            try fact.validate()
        }
        for cursor in cursors {
            try cursor.validate()
        }
        for coverage in coverageEvents {
            try coverage.validate()
        }
        for installationID in Set(facts.map(\.installationID)).sorted() {
            let found = try queryText("SELECT installation_id FROM installation WHERE installation_id = ?;") { statement in
                try self.bind(statement, 1, installationID)
            }
            guard found != nil else { throw UsageLedgerError.unknownInstallation(installationID) }
        }
        for installationID in Set(coverageEvents.map(\.installationID)).sorted() {
            let found = try queryText("SELECT installation_id FROM installation WHERE installation_id = ?;") { statement in
                try self.bind(statement, 1, installationID)
            }
            guard found != nil else { throw UsageLedgerError.unknownInstallation(installationID) }
        }

        var outcomes: [UsageLedgerFactOutcome] = []
        var cursorOutcomes: [UsageLedgerCursorOutcome] = []
        var coverageOutcomes: [UsageLedgerCoverageOutcome] = []
        try inTransaction {
            var before: [UsageLedgerStoredFactState?] = []
            if case .none = hours {} else {
                before = try facts.map {
                    try factState(installationID: $0.installationID, measurementSource: $0.measurementSource,
                                  sourceEventID: $0.sourceEventID, grain: $0.periodGrain)
                }
            }
            outcomes = try applyFactsInOpenTransaction(facts)
            for (index, fact) in facts.enumerated() where index < before.count {
                guard outcomes[index] == .inserted || outcomes[index] == .replaced else { continue }
                for row in UsageLedgerHourly.rows(for: fact, before: before[index], placement: hours) {
                    try addHourInOpenTransaction(fact, utcHour: row.utcHour, figures: row.figures)
                }
            }
            for cursor in cursors {
                cursorOutcomes.append(try upsert(cursor))
            }
            for coverage in coverageEvents {
                coverageOutcomes.append(try upsertCoverage(coverage))
            }
            if let launch = t3Launch {
                let key = CLISessionLauncher.prefix(launch.installation) + launch.file.cursorID
                if try metadataValue(forKey: key) != launch.file.sessionID {
                    try writeMetadata(key: key, value: launch.file.sessionID)
                }
            }
        }
        try ensurePrivateArtifacts()
        return (
            outcomes: outcomes,
            cursorOutcomes: cursorOutcomes,
            coverageOutcomes: coverageOutcomes
        )
    }

    // MARK: Coverage notices

    /// One durable coverage notice per (installation, source, adapter, cursor,
    /// kind, observed day).
    ///
    /// REPLACE, never ACCRUE: a key can cross midnight at most once per observed
    /// day — after the gap its baseline sits on the current day, so the next
    /// delta is same-day — and re-observing the identical close-out must be a
    /// no-op rather than a second lower bound.
    func upsertCoverage(_ coverage: UsageLedgerCoverageEvent) throws -> UsageLedgerCoverageOutcome {
        let digest = coverage.contentDigest
        let existing = try queryText(
            "SELECT content_digest FROM coverage_event WHERE installation_id = ? AND measurement_source = ? "
                + "AND adapter_id = ? AND cursor_id = ? AND coverage_kind = ? AND day_key = ?;"
        ) { statement in
            try self.bind(statement, 1, coverage.installationID)
            try self.bind(statement, 2, coverage.measurementSource)
            try self.bind(statement, 3, coverage.adapterID)
            try self.bind(statement, 4, coverage.cursorID)
            try self.bind(statement, 5, coverage.kind.rawValue)
            try self.bind(statement, 6, coverage.dayKey)
        }
        if existing == digest { return .recorded }
        try withStatement(
            "INSERT INTO coverage_event (installation_id, measurement_source, adapter_id, cursor_id, "
                + "coverage_kind, day_key, total_tokens, observed_at_ms, content_digest) "
                + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) "
                + "ON CONFLICT (installation_id, measurement_source, adapter_id, cursor_id, coverage_kind, day_key) "
                + "DO UPDATE SET total_tokens = excluded.total_tokens, observed_at_ms = excluded.observed_at_ms, "
                + "content_digest = excluded.content_digest;"
        ) { statement in
            try self.bind(statement, 1, coverage.installationID)
            try self.bind(statement, 2, coverage.measurementSource)
            try self.bind(statement, 3, coverage.adapterID)
            try self.bind(statement, 4, coverage.cursorID)
            try self.bind(statement, 5, coverage.kind.rawValue)
            try self.bind(statement, 6, coverage.dayKey)
            try self.bindInt64(statement, 7, coverage.totalTokens)
            try self.bindInt64(statement, 8, coverage.observedAtMs)
            try self.bind(statement, 9, digest)
            try self.stepToCompletion(statement)
        }
        return existing == nil ? .recorded : .replaced
    }

    /// The typed coverage notices this ledger holds, for one installation and
    /// one measurement source, over a closed accounting-day range.
    ///
    /// This is the seam a later read-only query surface uses to keep a
    /// lower-bound day visibly lower-bound: the notices are typed, they are
    /// never facts, and they carry no grain so they can never be summed into a
    /// day or a week. A notice is never a usage fact, so this can only ever
    /// REPORT a lower bound — it can never become one.
    ///
    /// Bounded and explicit: there is exactly ONE reader for this table, and it
    /// requires the installation, the source AND a closed day range. An
    /// unbounded "all coverage for this installation" scan is not offered, for
    /// the same reason the aggregate query surface does not offer one.
    public func coverageEvents(
        installationID: String,
        measurementSource: String,
        fromDayKey: String,
        toDayKey: String,
        kind: UsageLedgerCoverageEvent.Kind? = nil,
        limit: Int = 5_000
    ) throws -> [UsageLedgerCoverageEvent] {
        _ = try requireOpen()
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(measurementSource, field: "measurement_source", required: true)
        guard AccountingCalendar.date(fromDayKey: fromDayKey) != nil,
              AccountingCalendar.date(fromDayKey: toDayKey) != nil,
              fromDayKey <= toDayKey else {
            throw UsageLedgerError.invalidArgument("coverage day range must be a closed accounting-day range")
        }
        guard limit > 0, limit <= 100_000 else {
            throw UsageLedgerError.invalidArgument("coverage limit out of range")
        }
        return try withStatement(
            "SELECT adapter_id, cursor_id, coverage_kind, day_key, total_tokens, observed_at_ms "
                + "FROM coverage_event WHERE installation_id = ? AND measurement_source = ? "
                + "AND day_key >= ? AND day_key <= ? AND (? IS NULL OR coverage_kind = ?) "
                + "ORDER BY day_key, cursor_id, coverage_kind LIMIT ?;"
        ) { statement -> [UsageLedgerCoverageEvent] in
            try self.bind(statement, 1, installationID)
            try self.bind(statement, 2, measurementSource)
            try self.bind(statement, 3, fromDayKey)
            try self.bind(statement, 4, toDayKey)
            try self.bind(statement, 5, kind?.rawValue)
            try self.bind(statement, 6, kind?.rawValue)
            try self.bindInt64(statement, 7, Int64(limit))
            var events: [UsageLedgerCoverageEvent] = []
            while try self.stepRow(statement) {
                guard let adapter = self.columnText(statement, 0),
                      let cursor = self.columnText(statement, 1),
                      let rawKind = self.columnText(statement, 2),
                      let kind = UsageLedgerCoverageEvent.Kind(rawValue: rawKind),
                      let day = self.columnText(statement, 3),
                      let tokens = self.columnInt64(statement, 4),
                      let observed = self.columnInt64(statement, 5) else { continue }
                events.append(UsageLedgerCoverageEvent(
                    installationID: installationID,
                    measurementSource: measurementSource,
                    adapterID: adapter,
                    cursorID: cursor,
                    kind: kind,
                    dayKey: day,
                    totalTokens: tokens,
                    observedAtMs: observed
                ))
            }
            return events
        }
    }

    /// Reads one stored measurement back: its ledger-owned revision, its content
    /// digest, its counters and its money rows.
    ///
    /// A cumulative lane needs this to ACCRUE a day bucket. The day fact holds
    /// the whole day's accepted delta and is replaced at revision+1, so the
    /// planner must see the stored revision (to compute the next one) and the
    /// stored counters/money (to add this tick's delta to them) — reading them
    /// back is the only way to keep the accrual exact across a restart without
    /// inventing a second baseline store.
    public func factState(
        installationID: String,
        measurementSource: String,
        sourceEventID: String,
        grain: UsageLedgerPeriodGrain
    ) throws -> UsageLedgerStoredFactState? {
        _ = try requireOpen()
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(measurementSource, field: "measurement_source", required: true)
        try UsageLedgerFact.validateIdentifier(sourceEventID, field: "source_event_id", required: true)

        let header = try withStatement(
            "SELECT fact_id, source_revision, content_digest, total_tokens, input_tokens, cache_read_tokens, "
                + "cache_write_tokens, output_tokens, reasoning_tokens, api_call_count, tool_call_count, "
                + "active_milliseconds, pricing_snapshot_id, quality, project_id FROM usage_fact WHERE installation_id = ? "
                + "AND measurement_source = ? AND source_event_id = ? AND period_grain = ?;"
        ) { statement -> (factID: Int64, revision: Int64, digest: String, counts: UsageLedgerCounts, snapshot: String?, quality: MeasurementQuality?, project: String?)? in
            try self.bind(statement, 1, installationID)
            try self.bind(statement, 2, measurementSource)
            try self.bind(statement, 3, sourceEventID)
            try self.bind(statement, 4, grain.rawValue)
            guard try self.stepRow(statement) else { return nil }
            guard let factID = self.columnInt64(statement, 0),
                  let revision = self.columnInt64(statement, 1),
                  let digest = self.columnText(statement, 2) else { return nil }
            return (
                factID: factID,
                revision: revision,
                digest: digest,
                counts: UsageLedgerCounts(
                    totalTokens: self.columnInt64(statement, 3),
                    inputTokens: self.columnInt64(statement, 4),
                    cacheReadTokens: self.columnInt64(statement, 5),
                    cacheWriteTokens: self.columnInt64(statement, 6),
                    outputTokens: self.columnInt64(statement, 7),
                    reasoningTokens: self.columnInt64(statement, 8),
                    apiCallCount: self.columnInt64(statement, 9),
                    toolCallCount: self.columnInt64(statement, 10),
                    activeMilliseconds: self.columnInt64(statement, 11)
                ),
                snapshot: self.columnText(statement, 12),
                quality: self.columnText(statement, 13).flatMap(MeasurementQuality.init(rawValue:)),
                project: self.columnText(statement, 14)
            )
        }
        guard let header else { return nil }

        let money = try withStatement(
            "SELECT kind, amount_micro_usd FROM usage_money WHERE fact_id = ? ORDER BY kind;"
        ) { statement -> [UsageLedgerMoneyAmount] in
            try self.bindInt64(statement, 1, header.factID)
            var rows: [UsageLedgerMoneyAmount] = []
            while try self.stepRow(statement) {
                guard let rawKind = self.columnText(statement, 0),
                      let amount = self.columnInt64(statement, 1),
                      let kind = MoneyKind(rawValue: rawKind),
                      kind != .unsupported else { continue }
                rows.append(UsageLedgerMoneyAmount(kind: kind, amount: try MicroUSD(amount)))
            }
            return rows
        }

        return UsageLedgerStoredFactState(
            revision: header.revision,
            contentDigest: header.digest,
            counts: header.counts,
            money: money,
            pricingSnapshotID: header.snapshot,
            quality: header.quality,
            projectID: header.project
        )
    }

    /// Fact upserts for a batch that is ALREADY inside a transaction. Shared by
    /// `apply(facts:cursor:)` and the legacy importer, which must replace a whole
    /// fact set and rewrite its import receipt in ONE commit (a nested
    /// `BEGIN IMMEDIATE` would fail).
    func applyFactsInOpenTransaction(
        _ facts: [UsageLedgerFact], newPeerRows: [String: UsageLedgerMachineImport.PeerRow]? = nil
    ) throws -> [UsageLedgerFactOutcome] {
        let records = UsageProjectResolver.shared.recordedRepositories
        if Set(UsageProjectResolver.shared.gitProjectNames) != reconciledGitNames || Set(records.keys) != reconciledGitResolutions {
            try reconcileProjectNames()
        } else if !facts.isEmpty {
            // #200: with usage written anyway, records whose last walk moved
            // on by a day (or that a walk changed since the open).
            var aliasesChanged = false
            for (key, identity) in records where identity.needsSaving(over: savedGitResolutions[key]) {
                if let (metadataKey, value) = try gitResolutionUpdate(key: key, identity: identity) {
                    try writeMetadata(key: metadataKey, value: value)
                    if !identity.sameRecord(savedGitResolutions[key]) { aliasesChanged = true }
                }
                savedGitResolutions[key] = identity
            }
            if aliasesChanged { try reconcileProjectAliases(using: savedGitResolutions) }
        }
        return try withRepeatedStatements {
            try facts.map { fact in
                // A live plan already checked for identical rows and removed
                // superseded ones under this lock. Its event IDs are unique.
                // A conflicting INSERT must roll back the whole receipt.
                if let row = newPeerRows?[fact.sourceEventID] {
                    try insert(fact, digest: row.digest)
                    return .inserted
                }
                return try upsert(fact)
            }
        }
    }

    /// Reads one stored baseline. Plan 2 keeps this state in the ledger rather
    /// than in sidecar JSON so Plans 3-4 cannot invent a second cursor store.
    public func cursor(adapterID: String, cursorID: String) throws -> UsageLedgerCursorRecord? {
        try withStatement(
            "SELECT source_revision, content_digest, observed_at_ms, item_count, total_tokens, input_tokens, "
                + "output_tokens, cache_read_tokens, cache_write_tokens, api_call_count, tool_call_count, "
                + "active_milliseconds, reasoning_tokens, estimated_cost_micro_usd, actual_cost_micro_usd "
                + ", schema_epoch, byte_offset, source_size_bytes, source_modified_ms, carry_identity, "
                + "carry_model, carry_label, carry_at_ms FROM source_cursor WHERE adapter_id = ? AND cursor_id = ?;"
        ) { statement -> UsageLedgerCursorRecord? in
            try self.bind(statement, 1, adapterID)
            try self.bind(statement, 2, cursorID)
            guard try self.stepRow(statement) else { return nil }
            guard let revision = self.columnInt64(statement, 0),
                  let digest = self.columnText(statement, 1),
                  let observed = self.columnInt64(statement, 2) else { return nil }
            let basis = UsageLedgerCursorBasis(
                itemCount: self.columnInt64(statement, 3),
                totalTokens: self.columnInt64(statement, 4),
                inputTokens: self.columnInt64(statement, 5),
                outputTokens: self.columnInt64(statement, 6),
                cacheReadTokens: self.columnInt64(statement, 7),
                cacheWriteTokens: self.columnInt64(statement, 8),
                apiCallCount: self.columnInt64(statement, 9),
                toolCallCount: self.columnInt64(statement, 10),
                activeMilliseconds: self.columnInt64(statement, 11),
                reasoningTokens: self.columnInt64(statement, 12),
                estimatedCostMicroUSD: self.columnInt64(statement, 13),
                actualCostMicroUSD: self.columnInt64(statement, 14)
            )
            return UsageLedgerCursorRecord(
                adapterID: adapterID,
                cursorID: cursorID,
                sourceRevision: revision,
                contentDigest: digest,
                observedAtMs: observed,
                basis: basis,
                schemaEpoch: self.columnText(statement, 15),
                transcript: self.transcriptPosition(statement, from: 16)
            )
        }
    }

    // MARK: Fact upsert

    /// The cursor ids this ledger holds for one adapter, ordered and bounded.
    ///
    /// A cumulative lane needs to see the keys it baselined but that a COMPLETE
    /// sweep no longer returns — an archived or aged-out source row — so the
    /// resulting coverage gap stays visible instead of silently disappearing
    /// from the reconstruction.
    ///
    /// `prefix` scopes the enumeration to ONE namespace inside the adapter. A
    /// Hermes profile's baselines live under a per-profile namespace, and
    /// without it every profile would read every OTHER profile's keys and
    /// report them all as unobserved. The range is half-open
    /// (`>=` prefix, `<` the prefix's successor) rather than `LIKE`, so no
    /// wildcard or escape ambiguity is involved — the same discipline the legacy
    /// importer's namespace delete uses.
    public func cursorIDs(
        adapterID: String,
        prefix: String = "",
        limit: Int = 20_000
    ) throws -> [String] {
        _ = try requireOpen()
        try UsageLedgerFact.validateIdentifier(adapterID, field: "adapter_id", required: true)
        guard limit > 0, limit <= 100_000 else {
            throw UsageLedgerError.invalidArgument("cursor id limit out of range")
        }
        let upper = prefix.isEmpty ? nil : try Self.cursorIDPrefixUpperBound(prefix)
        // Two STATIC statements, chosen by a boolean: the scoped form never
        // interpolates, and an unscoped enumeration stays exactly the range scan
        // it was before.
        let sql = upper == nil
            ? "SELECT cursor_id FROM source_cursor WHERE adapter_id = ? ORDER BY cursor_id LIMIT ?;"
            : "SELECT cursor_id FROM source_cursor WHERE adapter_id = ? "
                + "AND cursor_id >= ? AND cursor_id < ? ORDER BY cursor_id LIMIT ?;"
        return try withStatement(sql) { statement -> [String] in
            try self.bind(statement, 1, adapterID)
            if let upper {
                try self.bind(statement, 2, prefix)
                try self.bind(statement, 3, upper)
                try self.bindInt64(statement, 4, Int64(limit))
            } else {
                try self.bindInt64(statement, 2, Int64(limit))
            }
            var ids: [String] = []
            while try self.stepRow(statement) {
                guard let id = self.columnText(statement, 0) else { continue }
                ids.append(id)
            }
            return ids
        }
    }

    /// The successor of `prefix` as a string: the smallest value that is greater
    /// than every string starting with `prefix`. Fail-closed — a prefix with no
    /// successor (a run of maximal scalars) is refused rather than silently
    /// widened into `LIKE` or into an unbounded scan.
    static func cursorIDPrefixUpperBound(_ prefix: String) throws -> String {
        var scalars = Array(prefix.unicodeScalars)
        while let last = scalars.last {
            if last.value < 0x10FFFF, let next = Unicode.Scalar(last.value + 1) {
                scalars[scalars.count - 1] = next
                return String(String.UnicodeScalarView(scalars))
            }
            scalars.removeLast()
        }
        throw UsageLedgerError.invalidArgument("cursor id prefix has no bounded successor")
    }

    /// Monotonic-revision upsert for one logical measurement, identified by
    /// (installation, measurement_source, source_event_id, period_grain).
    private func upsert(_ fact: UsageLedgerFact) throws -> UsageLedgerFactOutcome {
        let digest = fact.contentDigest
        let stored = try storedFactState(fact)
        guard let stored else {
            try insert(fact, digest: digest)
            return .inserted
        }
        if stored.revision == fact.sourceRevision {
            return stored.digest == digest ? .noOp : .conflictRejected
        }
        guard stored.revision < fact.sourceRevision else { return .stale }
        // Replacement is a delete + insert inside the caller's transaction, so
        // the fact and every money row swap together or not at all.
        try withStatement("DELETE FROM usage_fact WHERE fact_id = ?;") { statement in
            try self.bindInt64(statement, 1, stored.factID)
            try self.stepToCompletion(statement)
        }
        try insert(fact, digest: digest)
        return .replaced
    }

    private func storedFactState(_ fact: UsageLedgerFact) throws -> (factID: Int64, revision: Int64, digest: String)? {
        try withStatement(
            "SELECT fact_id, source_revision, content_digest FROM usage_fact WHERE installation_id = ? "
                + "AND measurement_source = ? AND source_event_id = ? AND period_grain = ?;"
        ) { statement -> (factID: Int64, revision: Int64, digest: String)? in
            try self.bind(statement, 1, fact.installationID)
            try self.bind(statement, 2, fact.measurementSource)
            try self.bind(statement, 3, fact.sourceEventID)
            try self.bind(statement, 4, fact.periodGrain.rawValue)
            guard try self.stepRow(statement) else { return nil }
            guard let factID = self.columnInt64(statement, 0),
                  let revision = self.columnInt64(statement, 1),
                  let digest = self.columnText(statement, 2) else { return nil }
            return (factID, revision, digest)
        }
    }

    private func insert(_ fact: UsageLedgerFact, digest: String) throws {
        let counts = fact.counts
        try withStatement(
            "INSERT INTO usage_fact (installation_id, measurement_source, source_event_id, source_revision, "
                + "content_digest, period_grain, day_key, week_key, harness, profile_id, parent_session_id, "
                + "child_session_id, provider, model, billing_class, quality, total_tokens, input_tokens, "
                + "cache_read_tokens, cache_write_tokens, output_tokens, reasoning_tokens, api_call_count, "
                + "tool_call_count, active_milliseconds, source_at_ms, observed_at_ms, pricing_snapshot_id, project_id) "
                + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
        ) { statement in
            try self.bind(statement, 1, fact.installationID)
            try self.bind(statement, 2, fact.measurementSource)
            try self.bind(statement, 3, fact.sourceEventID)
            try self.bindInt64(statement, 4, fact.sourceRevision)
            try self.bind(statement, 5, digest)
            try self.bind(statement, 6, fact.periodGrain.rawValue)
            try self.bind(statement, 7, fact.dayKey)
            try self.bind(statement, 8, fact.weekKey)
            try self.bind(statement, 9, fact.harness.rawValue)
            try self.bind(statement, 10, fact.harness == .hermes ? fact.profileID : nil)
            try self.bind(statement, 11, fact.parentSessionID)
            try self.bind(statement, 12, fact.childSessionID)
            try self.bind(statement, 13, fact.provider)
            try self.bind(statement, 14, fact.model)
            try self.bind(statement, 15, fact.billingClass.rawValue)
            try self.bind(statement, 16, fact.quality.rawValue)
            try self.bind(statement, 17, counts.totalTokens)
            try self.bind(statement, 18, counts.inputTokens)
            try self.bind(statement, 19, counts.cacheReadTokens)
            try self.bind(statement, 20, counts.cacheWriteTokens)
            try self.bind(statement, 21, counts.outputTokens)
            try self.bind(statement, 22, counts.reasoningTokens)
            try self.bind(statement, 23, counts.apiCallCount)
            try self.bind(statement, 24, counts.toolCallCount)
            try self.bind(statement, 25, counts.activeMilliseconds)
            try self.bindInt64(statement, 26, fact.sourceAtMs)
            try self.bindInt64(statement, 27, fact.observedAtMs)
            try self.bind(statement, 28, fact.pricingSnapshotID)
            try self.bind(statement, 29, fact.projectID ?? (fact.harness == .hermes ? nil : fact.profileID))
            try self.stepToCompletion(statement)
        }
        let factID = sqlite3_last_insert_rowid(try requireOpen())
        for row in fact.money {
            try withStatement("INSERT INTO usage_money (fact_id, kind, amount_micro_usd) VALUES (?, ?, ?);") { statement in
                try self.bindInt64(statement, 1, factID)
                try self.bind(statement, 2, row.kind.rawValue)
                try self.bindInt64(statement, 3, row.amount.value)
                try self.stepToCompletion(statement)
            }
        }
    }

    // MARK: Cursor upsert

    func upsert(_ cursor: UsageLedgerCursorUpdate) throws -> UsageLedgerCursorOutcome {
        let stored = try withStatement(
            "SELECT source_revision, content_digest FROM source_cursor WHERE adapter_id = ? AND cursor_id = ?;"
        ) { statement -> (revision: Int64, digest: String)? in
            try self.bind(statement, 1, cursor.adapterID)
            try self.bind(statement, 2, cursor.cursorID)
            guard try self.stepRow(statement) else { return nil }
            guard let revision = self.columnInt64(statement, 0),
                  let digest = self.columnText(statement, 1) else { return nil }
            return (revision: revision, digest: digest)
        }

        guard let stored else {
            try insertCursor(cursor)
            return .inserted
        }
        if stored.revision == cursor.sourceRevision {
            guard stored.digest == cursor.contentDigest else {
                throw UsageLedgerError.cursorRevisionConflict(
                    adapterID: cursor.adapterID,
                    cursorID: cursor.cursorID
                )
            }
            return .noOp
        }
        guard stored.revision < cursor.sourceRevision else {
            throw UsageLedgerError.staleCursorRevision(
                adapterID: cursor.adapterID,
                cursorID: cursor.cursorID,
                incoming: cursor.sourceRevision,
                stored: stored.revision
            )
        }
        try withStatement(
            "UPDATE source_cursor SET source_revision = ?, content_digest = ?, observed_at_ms = ?, "
                + "item_count = ?, total_tokens = ?, input_tokens = ?, output_tokens = ?, cache_read_tokens = ?, "
                + "cache_write_tokens = ?, api_call_count = ?, tool_call_count = ?, active_milliseconds = ?, "
                + "reasoning_tokens = ?, estimated_cost_micro_usd = ?, actual_cost_micro_usd = ?, schema_epoch = ?, "
                + "byte_offset = ?, source_size_bytes = ?, source_modified_ms = ?, carry_identity = ?, "
                + "carry_model = ?, carry_label = ?, carry_at_ms = ? "
                + "WHERE adapter_id = ? AND cursor_id = ?;"
        ) { statement in
            try self.bindInt64(statement, 1, cursor.sourceRevision)
            try self.bind(statement, 2, cursor.contentDigest)
            try self.bindInt64(statement, 3, cursor.observedAtMs)
            for (offset, column) in cursor.basis.columns.enumerated() {
                try self.bind(statement, Int32(4 + offset), column.value)
            }
            try self.bind(statement, 16, cursor.schemaEpoch)
            try self.bindTranscriptPosition(statement, cursor.transcript, from: 17)
            try self.bind(statement, 24, cursor.adapterID)
            try self.bind(statement, 25, cursor.cursorID)
            try self.stepToCompletion(statement)
        }
        return .advanced
    }

    private func insertCursor(_ cursor: UsageLedgerCursorUpdate) throws {
        try withStatement(
            "INSERT INTO source_cursor (adapter_id, cursor_id, source_revision, content_digest, observed_at_ms, "
                + "item_count, total_tokens, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, "
                + "api_call_count, tool_call_count, active_milliseconds, reasoning_tokens, "
                + "estimated_cost_micro_usd, actual_cost_micro_usd, schema_epoch, byte_offset, source_size_bytes, "
                + "source_modified_ms, carry_identity, carry_model, carry_label, carry_at_ms) "
                + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
        ) { statement in
            try self.bind(statement, 1, cursor.adapterID)
            try self.bind(statement, 2, cursor.cursorID)
            try self.bindInt64(statement, 3, cursor.sourceRevision)
            try self.bind(statement, 4, cursor.contentDigest)
            try self.bindInt64(statement, 5, cursor.observedAtMs)
            for (offset, column) in cursor.basis.columns.enumerated() {
                try self.bind(statement, Int32(6 + offset), column.value)
            }
            try self.bind(statement, 18, cursor.schemaEpoch)
            try self.bindTranscriptPosition(statement, cursor.transcript, from: 19)
            try self.stepToCompletion(statement)
        }
    }

    /// Binds the seven schema-v4 transcript-position columns starting at
    /// `index`, in the order the statements above name them. A counter lane
    /// (no position) binds seven NULLs.
    private func bindTranscriptPosition(
        _ statement: OpaquePointer,
        _ position: UsageLedgerTranscriptPosition?,
        from index: Int32
    ) throws {
        try bind(statement, index, position?.byteOffset)
        try bind(statement, index + 1, position?.sourceSizeBytes)
        try bind(statement, index + 2, position?.sourceModifiedMs)
        try bind(statement, index + 3, position?.carryIdentity)
        try bind(statement, index + 4, position?.carryModel)
        try bind(statement, index + 5, position?.carryLabel)
        try bind(statement, index + 6, position?.carryAtMs)
    }

    /// Reads the seven transcript-position columns; nil when the row is a
    /// counter-lane baseline (no byte offset recorded).
    private func transcriptPosition(_ statement: OpaquePointer, from index: Int32) -> UsageLedgerTranscriptPosition? {
        guard let offset = columnInt64(statement, index) else { return nil }
        return UsageLedgerTranscriptPosition(
            byteOffset: offset,
            sourceSizeBytes: columnInt64(statement, index + 1) ?? 0,
            sourceModifiedMs: columnInt64(statement, index + 2) ?? 0,
            carryIdentity: columnText(statement, index + 3),
            carryModel: columnText(statement, index + 4),
            carryLabel: columnText(statement, index + 5),
            carryAtMs: columnInt64(statement, index + 6)
        )
    }
}


// MARK: - Pricing provenance persistence (Plan 2, Task 4)

extension UsageLedgerStore {
    /// Metadata key holding the registry version the ledger resolves against.
    static let pricingRegistryVersionKey = "pricing_registry_version"

    /// Writes a content-addressed snapshot into the immutable provenance table.
    /// Idempotent by construction: `INSERT OR IGNORE` cannot fire the
    /// immutability triggers, and an identical snapshot has identical row keys.
    public func recordPricingSnapshot(_ snapshot: UsageLedgerPricingSnapshot) throws {
        _ = try requireOpen()
        try requireWritable() // a read-only store refuses, even when the snapshot is already stored
        // #150: the ledger actor opens the store every round, and this ran a
        // `BEGIN IMMEDIATE` (a write lock and a WAL commit) each time even
        // when the snapshot had been recorded long ago. Look first.
        if try pricingSnapshotIsRecorded(snapshot) { return }
        try inTransaction {
            try withStatement(
                "INSERT OR IGNORE INTO pricing_snapshot_header (snapshot_id, registry_version, row_count, "
                    + "recorded_at_ms) VALUES (?, ?, ?, ?);"
            ) { statement in
                try self.bind(statement, 1, snapshot.snapshotID)
                try self.bind(statement, 2, snapshot.registryVersion)
                try self.bindInt(statement, 3, snapshot.rows.count)
                try self.bindInt64(statement, 4, Self.currentMilliseconds())
                try self.stepToCompletion(statement)
            }
            for row in snapshot.rows {
                try withStatement(
                    "INSERT OR IGNORE INTO pricing_snapshot (snapshot_id, registry_version, provider, entry_id, "
                        + "entry_ordinal, matcher_ordinal, model_matcher, input_rate_micro_usd_per_mtok, "
                        + "output_rate_micro_usd_per_mtok, cache_read_rate_micro_usd_per_mtok, "
                        + "cache_write_rate_micro_usd_per_mtok, reasoning_rate_micro_usd_per_mtok, "
                        + "long_context_threshold_tokens, long_context_input_multiplier_micro, "
                        + "long_context_output_multiplier_micro, context_window_limit_tokens, source_url, "
                        + "verified_date, effective_from_ms, effective_until_ms) "
                        + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
                ) { statement in
                    try self.bind(statement, 1, snapshot.snapshotID)
                    try self.bind(statement, 2, snapshot.registryVersion)
                    try self.bind(statement, 3, row.provider)
                    try self.bind(statement, 4, row.entryID)
                    try self.bindInt(statement, 5, row.entryOrdinal)
                    try self.bindInt(statement, 6, row.matcherOrdinal)
                    try self.bind(statement, 7, row.modelMatcher)
                    try self.bindInt64(statement, 8, row.inputRate.microUSDPerMillionTokens)
                    try self.bindInt64(statement, 9, row.outputRate.microUSDPerMillionTokens)
                    try self.bind(statement, 10, row.cacheReadRate?.microUSDPerMillionTokens)
                    try self.bind(statement, 11, row.cacheWriteRate?.microUSDPerMillionTokens)
                    try self.bind(statement, 12, row.reasoningRate?.microUSDPerMillionTokens)
                    try self.bind(statement, 13, row.longContextThresholdTokens)
                    try self.bind(statement, 14, row.longContextInputMultiplierMicroUnits)
                    try self.bind(statement, 15, row.longContextOutputMultiplierMicroUnits)
                    try self.bind(statement, 16, row.contextWindowLimitTokens)
                    try self.bind(statement, 17, row.sourceURL)
                    try self.bind(statement, 18, row.verifiedDate)
                    try self.bind(statement, 19, row.effectiveFromMs)
                    try self.bind(statement, 20, row.effectiveUntilMs)
                    try self.stepToCompletion(statement)
                }
            }
            try withStatement("INSERT OR REPLACE INTO ledger_metadata (key, value) VALUES (?, ?);") { statement in
                try self.bind(statement, 1, Self.pricingRegistryVersionKey)
                try self.bind(statement, 2, snapshot.registryVersion)
                try self.stepToCompletion(statement)
            }
        }
    }

    /// True when `recordPricingSnapshot` would change nothing: the header and
    /// every one of its rows are stored and the ledger already resolves
    /// against this registry version. Read-only. A snapshot whose rows collide
    /// on their key stores fewer than it holds and is never "recorded" here,
    /// so it keeps taking the idempotent write path.
    func pricingSnapshotIsRecorded(_ snapshot: UsageLedgerPricingSnapshot) throws -> Bool {
        guard try metadataValue(forKey: Self.pricingRegistryVersionKey) == snapshot.registryVersion else { return false }
        let headerRows = try withStatement(
            "SELECT row_count FROM pricing_snapshot_header WHERE snapshot_id = ?;"
        ) { statement -> Int64? in
            try self.bind(statement, 1, snapshot.snapshotID)
            return try self.stepRow(statement) ? self.columnInt64(statement, 0) : nil
        }
        guard headerRows == Int64(snapshot.rows.count) else { return false }
        let storedRows = try withStatement(
            "SELECT count(*) FROM pricing_snapshot WHERE snapshot_id = ?;"
        ) { statement -> Int64 in
            try self.bind(statement, 1, snapshot.snapshotID)
            _ = try self.stepRow(statement)
            return self.columnInt64(statement, 0) ?? 0
        }
        return storedRows == Int64(snapshot.rows.count)
    }

    /// Resolves a model against the most recently recorded snapshot, with the
    /// same first-match-wins rule the registry uses: lower `entry_ordinal`
    /// wins, using the registry's case-insensitive substring/exact rules.
    /// When no matcher matches, the provider's catch-all fallback entry is
    /// returned, exactly as `ModelPricingRegistry` does. SQL narrows candidates
    /// with bound values, then the shared matcher enforces exact identifiers;
    /// the caller's model text is never interpolated into a statement.
    /// Mirrors `UsageLedgerPricingSnapshot.entry(provider:model:on:)` over the
    /// persisted rows, including the #6 dated-change rule.
    public func pricingEntry(provider: String, model: String, on date: UsagePricingDate = .current) throws -> UsageLedgerPricingRow? {
        let version = try metadataValue(forKey: Self.pricingRegistryVersionKey)
        if let found = try pricingEntry(provider: provider, model: model, registryVersion: version) {
            return PricingProvenance.dated(found.matched, among: found.candidates, on: date)
        }
        return try fallbackPricingEntry(provider: provider, registryVersion: version)
    }

    private static let pricingEntrySelect = "SELECT registry_version, provider, entry_id, entry_ordinal, "
        + "matcher_ordinal, model_matcher, input_rate_micro_usd_per_mtok, output_rate_micro_usd_per_mtok, "
        + "cache_read_rate_micro_usd_per_mtok, cache_write_rate_micro_usd_per_mtok, "
        + "reasoning_rate_micro_usd_per_mtok, long_context_threshold_tokens, "
        + "long_context_input_multiplier_micro, long_context_output_multiplier_micro, "
        + "context_window_limit_tokens, source_url, verified_date, effective_from_ms, effective_until_ms "
        + "FROM pricing_snapshot WHERE provider = ? AND registry_version = ? "

    private func fallbackPricingEntry(provider: String, registryVersion: String?) throws -> UsageLedgerPricingRow? {
        try withStatement(
            Self.pricingEntrySelect + "AND entry_id = ? ORDER BY matcher_ordinal LIMIT 1;"
        ) { statement -> UsageLedgerPricingRow? in
            try self.bind(statement, 1, provider)
            try self.bind(statement, 2, registryVersion)
            try self.bind(statement, 3, PricingProvenance.fallbackEntryID(provider: provider))
            return try self.pricingRow(from: statement)
        }
    }

    private func pricingEntry(
        provider: String,
        model: String,
        registryVersion: String?
    ) throws -> (matched: UsageLedgerPricingRow, candidates: [UsageLedgerPricingRow])? {
        try withStatement(
            Self.pricingEntrySelect + "AND instr(lower(?), lower(model_matcher)) > 0 "
                + "ORDER BY entry_ordinal, matcher_ordinal;"
        ) { statement -> (matched: UsageLedgerPricingRow, candidates: [UsageLedgerPricingRow])? in
            try self.bind(statement, 1, provider)
            try self.bind(statement, 2, registryVersion)
            try self.bind(statement, 3, model)
            let normalized = model.lowercased()
            var matched: UsageLedgerPricingRow?
            var candidates: [UsageLedgerPricingRow] = []
            while let row = try self.pricingRow(from: statement) {
                guard ModelPricingRegistry.matches(model: normalized, matcher: row.modelMatcher) else { continue }
                if matched == nil {
                    matched = row
                    // An undated first match is the answer, as before #6.
                    if !row.isDated { return (row, [row]) }
                }
                candidates.append(row)
            }
            return matched.map { ($0, candidates) }
        }
    }

    private func pricingRow(from statement: OpaquePointer) throws -> UsageLedgerPricingRow? {
            guard try self.stepRow(statement) else { return nil }
            guard let registryVersion = self.columnText(statement, 0),
                  let storedProvider = self.columnText(statement, 1),
                  let entryID = self.columnText(statement, 2),
                  let entryOrdinal = self.columnInt64(statement, 3),
                  let matcherOrdinal = self.columnInt64(statement, 4),
                  let matcher = self.columnText(statement, 5),
                  let inputRate = self.columnInt64(statement, 6),
                  let outputRate = self.columnInt64(statement, 7),
                  let sourceURL = self.columnText(statement, 15),
                  let verifiedDate = self.columnText(statement, 16),
                  let input = try? MicroUSDRatePerMillionTokens(microUSDPerMillionTokens: inputRate),
                  let output = try? MicroUSDRatePerMillionTokens(microUSDPerMillionTokens: outputRate) else {
                return nil
            }
            func rate(_ index: Int32) -> MicroUSDRatePerMillionTokens? {
                guard let micro = self.columnInt64(statement, index) else { return nil }
                return try? MicroUSDRatePerMillionTokens(microUSDPerMillionTokens: micro)
            }
            return UsageLedgerPricingRow(
                registryVersion: registryVersion,
                provider: storedProvider,
                entryID: entryID,
                entryOrdinal: Int(entryOrdinal),
                matcherOrdinal: Int(matcherOrdinal),
                modelMatcher: matcher,
                inputRate: input,
                outputRate: output,
                cacheReadRate: rate(8),
                cacheWriteRate: rate(9),
                reasoningRate: rate(10),
                longContextThresholdTokens: self.columnInt64(statement, 11),
                longContextInputMultiplierMicroUnits: self.columnInt64(statement, 12),
                longContextOutputMultiplierMicroUnits: self.columnInt64(statement, 13),
                contextWindowLimitTokens: self.columnInt64(statement, 14),
                sourceURL: sourceURL,
                verifiedDate: verifiedDate,
                effectiveFromMs: self.columnInt64(statement, 17),
                effectiveUntilMs: self.columnInt64(statement, 18)
            )
    }
}


// MARK: - Bounded queries (Plan 2, Task 5)

extension UsageLedgerStore {
    /// Runs one bounded, explicitly filtered aggregation.
    ///
    /// The grain, the closed period, the non-empty source allowlist, the
    /// grouping count and the limit are all validated before SQLite is touched,
    /// and the SQL is assembled only from static fragments with bound values.
    public func query(
        _ filter: UsageLedgerFilter,
        grouping: [UsageLedgerGrouping],
        limit: Int
    ) throws -> UsageLedgerQueryResult {
        try Self.validate(
            grouping: grouping,
            grain: filter.grain,
            limit: limit,
            weekKeyedDays: !filter.uncoveredWeeks.isEmpty
        )
        try filter.validate()
        return try withRollupWindow(filter) {
            try UsageLedgerQueryEngine.make(store: self, filter: filter, grain: filter.grain).run(grouping: grouping, limit: limit)
        }
    }

    /// #177 C2: a lone day-grain read on a snapshot of its own (a read-only
    /// store, or the caller's transaction) folds the rollups of its clean
    /// days and lifts only the rest.
    private func withRollupWindow<T>(_ filter: UsageLedgerFilter, _ body: () throws -> T) throws -> T {
        if activeLiftWindow == nil, filter.grain == .day, !UsageLedgerFoldOracle.usesLegacyEngine,
           !UsageLedgerRollupControl.readsDisabled, isReadOnly || !isAutocommitting,
           let from = filter.periodFrom, let to = filter.periodTo, rollupsReadable(),
           let window = UsageLedgerLift.Window(dayFrom: from, dayTo: to) {
            return try withLiftedWindow(window) { try body() }
        }
        return try body()
    }

    /// Sums of per-fact `measures` over the facts `filter` selects, one row
    /// per value of `grouping` (bounded like `query`; a missing sum is 0).
    /// Same predicates, fold and rollups as `query`, so the sums join onto
    /// its aggregates.
    func measureSums(
        _ filter: UsageLedgerFilter,
        grouping: UsageLedgerGrouping,
        measures: [UsageLedgerMeasure]
    ) throws -> [String?: [Int64]] {
        try Self.validate(grouping: [grouping], grain: filter.grain, limit: 1)
        try filter.validate()
        return try withRollupWindow(filter) {
            let engine = UsageLedgerQueryEngine.make(store: self, filter: filter, grain: filter.grain)
            let context = engine.withSQL(grouping: [grouping]), predicates = engine.predicateSQL()
            let group = engine.groupExpression(grouping)
            let sums = measures.map { "coalesce(\(engine.measure($0)), 0)" }.joined(separator: ", ")
            let sql = "\(context.sql)SELECT \(group), \(sums) FROM \(context.source) f \(predicates.sql) GROUP BY \(group) LIMIT ?;"
            let bindings = context.bindings + predicates.bindings + [.int64(Int64(UsageLedgerQueryLimits.maximumLimit))]
            var result: [String?: [Int64]] = [:]
            try withStatement(sql) { statement in
                try bindAll(statement, bindings)
                while try stepRow(statement) {
                    result[columnText(statement, 0)] = measures.indices.map { columnInt64(statement, Int32($0 + 1)) ?? 0 }
                }
            }
            return result
        }
    }

    /// Runs several differently-grained queries and returns one labelled
    /// section per grain. Sections are never combined into a single figure.
    public func queryAcrossGrains(
        _ filters: [UsageLedgerFilter],
        grouping: [UsageLedgerGrouping],
        limit: Int
    ) throws -> [UsageLedgerQueryResult] {
        var results: [UsageLedgerQueryResult] = []
        for filter in filters {
            results.append(try query(filter, grouping: grouping, limit: limit))
        }
        return results
    }

    /// `weekKeyedDays`: a week-composed day read (s127) keys each day fact by
    /// its ISO week, so the `week` grouping is meaningful there as well.
    static func validate(
        grouping: [UsageLedgerGrouping],
        grain: UsageLedgerPeriodGrain,
        limit: Int,
        weekKeyedDays: Bool = false
    ) throws {
        guard grouping.count <= UsageLedgerQueryLimits.maximumGroupings else {
            throw UsageLedgerError.tooManyGroupings(grouping.count)
        }
        guard limit >= 1 else { throw UsageLedgerError.invalidLimit(limit) }
        guard limit <= UsageLedgerQueryLimits.maximumLimit else { throw UsageLedgerError.limitTooLarge(limit) }
        for dimension in grouping {
            guard let required = dimension.requiredGrain else { continue }
            if weekKeyedDays && dimension == .week && grain == .day { continue }
            guard required == grain else {
                throw UsageLedgerError.incompatibleGrouping(grain: grain.rawValue, dimension: dimension.rawValue)
            }
        }
    }
}

/// `UsageLedgerStore.withInterrupt`'s context.
final class UsageLedgerInterrupt {
    let cancelled: () -> Bool
    init(_ cancelled: @escaping () -> Bool) { self.cancelled = cancelled }
}
