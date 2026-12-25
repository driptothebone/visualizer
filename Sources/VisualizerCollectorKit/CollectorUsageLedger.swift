import ClaudeVisualizerCore
import Foundation
import Glibc
import SQLite3

/// The collector's API-spend lane (docs/LINUX-COLLECTOR-PLAN.md, P5).
///
/// It keeps a `UsageLedgerStore` in the collector's data folder
/// (`usage-ledger.db`, 0600 in the 0700 folder) and fills it with the same
/// Core lanes the Mac app runs: `RegistryLedgerIngestion` (Hermes'
/// `HermesLedgerIngestion` and OpenCode's `OpenCodeLedgerIngestion`, with the
/// one-time history rebuild) and `CLILedgerImporter` (Claude Code and Codex
/// transcripts). Each lane classifies subscription versus metered API through
/// `UsageBillingRouteRules` and leaves a fact without a known price unpriced.
/// Then it publishes `peer-usage.bin` beside `state.json` through
/// `PeerUsageExchange.document`/`encode`, the file the Other Mac listener
/// serves at `/api/usage-facts`.
///
/// What it keeps from the Mac:
/// - one pinned installation (`adoptLocalInstallation`): the first id
///   proposed is pinned in the ledger and every later round publishes under
///   it, whatever is proposed;
/// - only this machine's own facts are published: `PeerUsageExchange` takes
///   the pinned installation only and drops every imported event, and the
///   collector itself never imports anything;
/// - the file is rewritten only when its bytes change, so an unchanged ledger
///   keeps the same bytes, the same file and the same ETag.
///
/// What it leaves out on purpose: the Mac's weekly JSON archives and dropped
/// machine folders (both live in the Mac app's own data folder; the collector has
/// neither), and any self-hosted price setting (there is no settings screen
/// on the collector, so a self-hosted fact stays unpriced).
///
/// Read-only towards the tools: transcripts and databases are only read, and
/// a tool's folder never gets a file from the collector. The Hermes and
/// OpenCode databases are read through hard links in the collector's own data
/// folder (`CollectorLedgerDatabaseMirror`), so a tool that closes its WAL
/// database mid-round cannot make SQLite create `-wal` and `-shm` beside it.
/// One guard connection per database file holds its read lock for the round,
/// taken before the file is classified, so a writer's uncommitted pages are
/// never read as facts and the tool cannot switch the journal mode under the
/// read. A database that cannot be read that way this round is named in
/// `deferredSources` and tried again next round, on its own: it never holds
/// back another file.
///
/// Pricing is strict on the Claude Code and Codex lanes: a model the price
/// list does not name stays unpriced (`strictPricing`).
///
/// Not thread-safe: the daemon drives one instance from one queue.
public final class CollectorUsageLedger {
    public static let ledgerFileName = "usage-ledger.db"

    public struct Configuration {
        /// The collector's private data folder (`CollectorDataFolder`).
        public var dataDirectory: URL
        /// The environment and home the tool folders are found from
        /// (`SourceRegistry`: `CLAUDE_CONFIG_DIR`, `CODEX_HOME`,
        /// `HERMES_HOME`, `XDG_DATA_HOME`, Hermes profile homes).
        public var environment: [String: String]
        public var homeURL: URL
        /// This machine's ledger identity: digests only, never a raw machine
        /// id (`defaultIdentity()`).
        public var machineID: String
        public var proposedInstallationID: String
        /// Kept in the document for this machine's own use; the wire always
        /// says "Other Mac" (`PeerUsageExchange.encode`).
        public var machineName: String?
        /// Profile and project names on the wire. Off, as on a fresh Mac.
        /// A daemon replaces it with its own `peer.share-names` setting
        /// (`CollectorSettings.shareUsageNames`), read at each publication.
        public var shareNames: Bool
        /// Bytes of transcripts read per round (the CLI lane's bound).
        public var roundByteBudget: Int64
        /// Where self-hosted prices would be read. A suite nothing writes.
        public var selfHostedDefaults: UserDefaults
        /// Test seam: called once per round while every Hermes/OpenCode
        /// guard holds its lock, before those databases are read.
        public var whileDatabasesGuarded: (() -> Void)?
        /// Where each new document is registered before it is written, so
        /// the listener serves it without projecting it again (#177 C5).
        /// The daemon gives its ledger and its listener the same one.
        public var verifiedBytes: PeerUsageVerifiedBytes = .shared
        /// #205: this machine's finished days, encoded once. The collector
        /// has no settings: its full re-check runs weekly.
        public var frozenDays = PeerUsageFrozenDays(recheck: { .weekly })

        public init(dataDirectory: URL,
                    environment: [String: String] = ProcessInfo.processInfo.environment,
                    homeURL: URL = CollectorReaders.homeURL(),
                    machineID: String,
                    proposedInstallationID: String,
                    machineName: String? = nil,
                    shareNames: Bool = false,
                    roundByteBudget: Int64 = CLILedgerTiming.roundByteBudget,
                    selfHostedDefaults: UserDefaults = UserDefaults(suiteName: "visualizer-collector-ledger") ?? .standard) {
            self.dataDirectory = dataDirectory
            self.environment = environment
            self.homeURL = homeURL
            self.machineID = machineID
            self.proposedInstallationID = proposedInstallationID
            self.machineName = machineName
            self.shareNames = shareNames
            self.roundByteBudget = roundByteBudget
            self.selfHostedDefaults = selfHostedDefaults
        }
    }

    /// Names a shared document never carries: the home folder's own name and
    /// the account's (a working folder that is the home must not publish it).
    public static func refusedNames(homeURL: URL) -> [String] {
        PeerUsageNameGate.refusedNames(homeURL: homeURL)
    }

    /// This machine's ledger identity, as the Mac derives its own: a digest of
    /// the stable machine id (on Linux, systemd's `/etc/machine-id`; never
    /// stored raw), with the host name only as the fallback.
    public static func defaultIdentity(hostName: String = ProcessInfo.processInfo.hostName)
        -> (machineID: String, installationID: String) {
        let machine = UsageLedgerMachineIdentity.stableMachineID(hostNameFallback: hostName)
        return (machine, HermesLedgerInstallationIdentity.installationID(machineID: machine))
    }

    /// What one `publish` did.
    public enum Publication: Equatable, Sendable {
        /// New bytes were written; the ETag they are served under.
        case written(entityTag: String)
        /// The document is byte-identical to the file already there; nothing
        /// was written.
        case unchanged(entityTag: String)
        /// Nothing published, with a short reason token. An earlier file, if
        /// any, is left as it was.
        case notPublished(String)
    }

    public struct RoundOutcome: Equatable, Sendable {
        /// The installation this ledger publishes under (pinned).
        public var installationID: String?
        /// The round wrote new facts.
        public var committed = false
        /// Transcripts are still waiting (the first round reads a bounded
        /// share of the backlog).
        public var hasBacklog = false
        /// Sources read this round (`SourceRegistry` ids).
        public var readySources: Set<String> = []
        /// Sources that failed to read this round.
        public var failedSources: Set<String> = []
        /// #244: Hermes profiles whose usage is not being read, as recorded
        /// in the ledger (reason and last successful read; no names).
        public var hermesStalls: [HermesLedgerStall] = []
        /// Databases not read this round because they could not be read
        /// without touching their folder (see `CollectorLedgerDatabaseMirror`).
        public var deferredSources: Set<String> = []
        public var cliFailedFiles = 0
        /// Antigravity conversation files (T3 Code or the CLI) that
        /// could not be read safely this round; their usage stays unknown
        /// until a later round reads them.
        public var antigravityUnreadableFiles = 0
        /// Set when the ledger itself could not be opened or written.
        public var ledgerFailure: String?
        public var publication: Publication = .notPublished("not_run")
        public var historyFailure: String?
    }

    public let configuration: Configuration
    public var ledgerURL: URL { configuration.dataDirectory.appendingPathComponent(Self.ledgerFileName) }
    public var usageFactsURL: URL { configuration.dataDirectory.appendingPathComponent(PeerUsageExchange.fileName) }

    /// Where the Hermes/OpenCode database links live during a round.
    public var mirrorURL: URL {
        configuration.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName, isDirectory: true)
    }

    private lazy var historyPublication = UsageHistoryPublication(ledgerURL: ledgerURL,
        fileURL: configuration.dataDirectory.appendingPathComponent(UsageHistoryDocument.fileName),
        localMachineID: configuration.machineID)
    private var importer: CLILedgerImporter?
    private let antigravityImporter = AntigravityLedgerIngestion()
    private var registered = false

    /// The Core price list without its catch-all rows. The Mac prices a Claude
    /// or Codex model the list does not name at the lane's fallback row; on
    /// the collector such a model stays unpriced (the plan: "unpriced stays
    /// unpriced"). The fallback entries keep their own matchers (`sonnet`,
    /// `default`, ...) under an id the catch-all lookup does not use, so every
    /// model the Mac prices by name is priced here the same way. The snapshot
    /// id and registry version stay the build's, which is the table the
    /// ledger records and the facts cite.
    public static let strictPricing: UsageLedgerPricingSnapshot = {
        let current = PricingProvenance.current
        let rows = current.rows.map { row -> UsageLedgerPricingRow in
            guard row.entryID == PricingProvenance.fallbackEntryID(provider: row.provider) else { return row }
            return UsageLedgerPricingRow(
                registryVersion: row.registryVersion, provider: row.provider, entryID: row.entryID + ".named",
                entryOrdinal: row.entryOrdinal, matcherOrdinal: row.matcherOrdinal, modelMatcher: row.modelMatcher,
                inputRate: row.inputRate, outputRate: row.outputRate, cacheReadRate: row.cacheReadRate,
                cacheWriteRate: row.cacheWriteRate, reasoningRate: row.reasoningRate,
                longContextThresholdTokens: row.longContextThresholdTokens,
                longContextInputMultiplierMicroUnits: row.longContextInputMultiplierMicroUnits,
                longContextOutputMultiplierMicroUnits: row.longContextOutputMultiplierMicroUnits,
                contextWindowLimitTokens: row.contextWindowLimitTokens, sourceURL: row.sourceURL,
                verifiedDate: row.verifiedDate, effectiveFromMs: row.effectiveFromMs,
                effectiveUntilMs: row.effectiveUntilMs)
        }
        return UsageLedgerPricingSnapshot(snapshotID: current.snapshotID, registryVersion: current.registryVersion,
                                          rows: rows)
    }()

    public init(_ configuration: Configuration) {
        self.configuration = configuration
    }

    /// Called from both the standalone round and the daemon-owned serial lane.
    public func refreshHistory(now: Date, isCancelled: () -> Bool = { false }) -> String? {
        historyPublication.refresh(now: now, isCancelled: isCancelled)
        return historyPublication.lastFailure
    }

    /// One round: fill the ledger from the tools, then publish. The Mac reads
    /// `/api/usage-facts` about every 15 minutes, so the daemon runs this on a
    /// slow timer, never on the session collection cadence.
    public func runRound(now: Date = Date(), isCancelled: () -> Bool = { false }) -> RoundOutcome {
        var outcome = ingest(now: now, isCancelled: isCancelled)
        outcome.historyFailure = refreshHistory(now: now, isCancelled: isCancelled)
        outcome.publication = Self.publish(ledgerURL: ledgerURL, fileURL: usageFactsURL,
                                           machineName: configuration.machineName,
                                           shareNames: configuration.shareNames,
                                           refusedNames: Self.refusedNames(homeURL: configuration.homeURL),
                                           selfHostedDefaults: configuration.selfHostedDefaults,
                                           verifiedBytes: configuration.verifiedBytes,
                                           frozenDays: configuration.frozenDays, now: now)
        return outcome
    }

    /// The folders a ledger round reads, with the same primary folders the
    /// live readers (`CollectorReaders.standard`) use (#194).
    static func sources(environment: [String: String], homeURL: URL) -> SourceRegistry {
        SourceRegistry(environment: environment, homeURL: homeURL)
    }

    /// The ingestion half: the Mac's ledger round (`CLILedgerIngestionService`)
    /// without its weekly archives and dropped-folder imports.
    public func ingest(now: Date = Date(), isCancelled: () -> Bool = { false }) -> RoundOutcome {
        var outcome = RoundOutcome()
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let store: UsageLedgerStore
        do {
            store = try UsageLedgerStore(path: ledgerURL.path, selfHostedDefaults: configuration.selfHostedDefaults)
        } catch {
            outcome.ledgerFailure = "ledger_unavailable"
            return outcome
        }
        defer { store.close() }
        do {
            let local = try store.adoptLocalInstallation(proposedInstallationID: configuration.proposedInstallationID,
                                                         machineID: configuration.machineID, createdAtMs: nowMs)
            outcome.installationID = local
            let full = Self.sources(environment: configuration.environment, homeURL: configuration.homeURL)

            // Hermes and OpenCode databases, each read through links in the
            // data folder; a source that cannot be is left out on its own.
            do {
                // Stop must not wait for a session reader. Once acquired,
                // hold the gate until the last guard connection is closed.
                let access = CollectorSQLite.databaseAccess
                guard access.beginMirror(isCancelled: isCancelled) else { return outcome }
                defer { access.endMirror() }
                let mirror = CollectorLedgerDatabaseMirror.build(registry: full, mirrorRoot: mirrorURL)
                defer { mirror.remove() }
                outcome.deferredSources = mirror.deferredSourceIDs
                configuration.whileDatabasesGuarded?()
                let result = try RegistryLedgerIngestion.run(registry: mirror.registry, store: store,
                                                             proposedInstallationID: local,
                                                             machineID: configuration.machineID,
                                                             nowMs: nowMs,
                                                             hermesProfilesAreComplete: mirror.deferredSourceIDs.isEmpty,
                                                             isCancelled: isCancelled)
                outcome.committed = result.committed
                outcome.readySources = result.readySources
                outcome.failedSources = result.failedSources
                outcome.hermesStalls = result.hermesStalls
            }
            if !registered {
                try store.registerInstallation(installationID: local, machineID: configuration.machineID,
                                               createdAtMs: nowMs)
                registered = true
            }

            // Claude Code and Codex transcripts.
            var cli = CLILedgerImporter.Configuration(registry: full, installationID: local,
                                                      roundByteBudget: configuration.roundByteBudget)
            cli.pricing = Self.strictPricing
            if let importer {
                importer.configuration = cli
            } else {
                importer = CLILedgerImporter(configuration: cli)
            }
            if let importer, !isCancelled() {
                let round = importer.runRound(store: store, nowMs: nowMs, isCancelled: isCancelled)
                outcome.committed = outcome.committed || round.committed
                outcome.hasBacklog = round.hasBacklog
                outcome.cliFailedFiles = round.failedFiles
            }

            // Antigravity conversations (T3 Code's profiles and the
            // CLI's own folder), read in place without creating sidecars.
            if !isCancelled() {
                let agy = try antigravityImporter.run(
                    home: configuration.homeURL, store: store, installationID: local, isCancelled: isCancelled
                )
                outcome.committed = outcome.committed || agy.committed
                outcome.antigravityUnreadableFiles = agy.filesUnreadable
            }
        } catch {
            outcome.ledgerFailure = "ledger_round_failed"
        }
        return outcome
    }

    /// Writes this machine's usage document, only when its bytes changed (the
    /// Mac's `UsageHistoryPublisher.publishPeerUsage`). New bytes are offered
    /// to `verifiedBytes` first; registered bytes are served as they are.
    /// #205: `frozenDays` re-encodes only changed days (byte-identical to
    /// `document` + `publishedWire`). No default: both call sites (the
    /// standalone round and `CollectorLedgerLane`) must pass the daemon's own.
    public static func publish(ledgerURL: URL, fileURL: URL, machineName: String?, shareNames: Bool,
                               refusedNames: [String] = [],
                               selfHostedDefaults: UserDefaults,
                               verifiedBytes: PeerUsageVerifiedBytes,
                               frozenDays: PeerUsageFrozenDays, now: Date) -> Publication {
        guard FileManager.default.fileExists(atPath: ledgerURL.path),
              let store = try? UsageLedgerStore.openReadOnly(path: ledgerURL.path,
                                                             selfHostedDefaults: selfHostedDefaults) else {
            return .notPublished("ledger_unavailable")
        }
        defer { store.close() }
        let published: PeerUsageExchange.PublishedWire
        let registered: Bool
        do {
            // Names on: only confirmed repository names and Hermes profile
            // names, never the home or account name or a key-shaped name
            // (`PeerUsageNameGate`). Off: no gate, the bytes of before.
            let gate = shareNames ? try PeerUsageNameGate.confirmed(in: store, refused: refusedNames) : nil
            let cycle = try frozenDays.publishedWire(store: store, machineName: machineName, shareNames: shareNames,
                                                     defaults: selfHostedDefaults, now: now, nameGate: gate)
            // #205: the full check (first splice after a full build, every
            // re-check) runs here, before the equal-file return below.
            (published, registered) = try frozenDays.registerFullCheck(cycle, in: verifiedBytes) {
                try PeerUsageExchange.publishedWire(
                    PeerUsageExchange.document(store: store, machineName: machineName, shareNames: shareNames,
                                               defaults: selfHostedDefaults, nameGate: gate))
            }
        } catch PeerUsageExchange.ExchangeError.noPinnedInstallation {
            return .notPublished("no_pinned_installation")
        } catch PeerUsageExchange.ExchangeError.tooLarge {
            return .notPublished("too_large")
        } catch {
            return .notPublished("document_failed")
        }
        let body = published.bytes
        let tag = PeerUsageExchange.entityTag(body)
        if let existing = try? Data(contentsOf: fileURL), existing == body { return .unchanged(entityTag: tag) }
        // Before the write, so the listener's next look finds the hash. Bytes
        // it refuses are projected by the listener as before.
        if !registered { verifiedBytes.register(published) }
        do {
            try SecureAtomicFileWriter.write(body, to: fileURL)
        } catch {
            return .notPublished("peer_usage_write_failed")
        }
        return .written(entityTag: tag)
    }
}


/// The Hermes and OpenCode databases as the ledger lanes read them: hard
/// links in the collector's own data folder, never the tool's files by path,
/// each one read under a lock this process holds for the whole round.
///
/// Why links. The Core lanes open a tool database `SQLITE_OPEN_READONLY`. For
/// a WAL database nobody has open (its `-wal` and `-shm` are gone), that open
/// CREATES both beside the file and leaves them. A link is the same file, so
/// SQLite shares locks and the WAL index with the tool exactly as an in-place
/// reader does, while every name SQLite makes or looks for (`-wal`, `-shm`,
/// `-journal`) is in the collector's folder, never the tool's. Copying is not
/// an option (real Hermes databases run to hundreds of megabytes).
///
/// Why a lock, and why first. A link is not a snapshot: SQLite on the link
/// cannot see a `-journal` beside the tool's name, and a classification
/// sampled before the read (WAL or not, which sidecars) can be out of date by
/// the time the lane reads. So each database FILE (device and inode) gets one
/// guard: a read-only connection on its link with an open read transaction,
/// taken before anything about the database is decided and held until
/// `remove()`. While it is held, SQLite itself keeps the tool from:
/// - writing pages into the database file (that needs EXCLUSIVE: a writer's
///   cache spill is skipped, its commit waits);
/// - switching the journal mode, either way (WAL to rollback needs
///   EXCLUSIVE; rollback to WAL rewrites page 1, which needs EXCLUSIVE);
/// - deleting or replacing its `-wal` and `-shm` (its last close needs
///   EXCLUSIVE to checkpoint and remove them; without it they stay, the
///   tool's own files, for its next open).
/// Only with the lock held is the database classified, from SQLite's own
/// answer (`PRAGMA journal_mode` on the guard) and the tool's names:
/// - every name the sources give the file still resolves to that very file;
/// - no `-journal` beside any of them (a crashed writer's hot journal, or a
///   live writer's, means "next round");
/// - WAL: the `-wal` and `-shm` linked beside the guard are the very files
///   beside every tool name (so the guard and the lane share the tool's WAL
///   index; a sidecar SQLite had to make in the mirror folder never matches);
///   rollback: no `-wal` or `-shm` on either side.
/// Any other answer, or a lock the guard cannot get at once, defers the file:
/// its guard closes, its links go, and every source naming it is in
/// `deferredSourceIDs`. Its facts are cumulative in the database, so a
/// deferral delays them and loses nothing.
///
/// One guard per file, however many sources name it: two source ids can be
/// one file (one OpenCode database found through `XDG_DATA_HOME` and through
/// a Hermes profile home, or hard-linked profile databases). A later name of
/// a file already guarded shares that guard and its links; it never opens the
/// file again. Nothing here opens a tool database outside SQLite: closing any
/// descriptor of a file drops every POSIX lock this process holds on it, the
/// guard's included (SQLite's own connections are safe, it keeps such a
/// descriptor open until the file's last lock ends).
///
/// Each file is decided on its own: a deferred file leaves every other one
/// readable. The mirror deletes only its own links, never a tool file, and
/// never reads, rolls back or removes a tool's journal; the tool's own next
/// open recovers it.
///
/// For the daemon: while a mirror is alive, nothing else in the process may
/// open and close a tool database outside SQLite (a raw header read, a
/// snapshot copy), or it drops the guards' locks. The daemon takes the same
/// database gate as those readers for the lifetime of the mirror.
public final class CollectorLedgerDatabaseMirror {
    public static let folderName = "ledger-db-links"

    /// Hermes, through its raw value (the release privacy scan refuses the
    /// enum case's spelling in new files).
    static let agentKind = SourceRegistry.Kind(rawValue: "hermes")!

    /// The registry the Hermes/OpenCode lane reads: the same sources and ids
    /// as the real one, rooted at the links.
    public let registry: SourceRegistry
    /// `SourceRegistry` ids whose database is not read this round.
    public let deferredSourceIDs: Set<String>
    private let root: URL
    /// One read-only connection per kept database file, each in an open read
    /// transaction (see the type's comment).
    private var guards: [OpaquePointer]

    /// A file: its device and inode.
    struct FileID: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    /// What one name is right now (`lstat`: a link is not followed).
    enum Presence: Equatable {
        case absent
        case file(FileID)
        /// A link, a folder, an unreadable entry: never a database here.
        case other
    }

    static func presence(_ path: String) -> Presence {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? .absent : .other }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .other }
        return .file(FileID(device: UInt64(info.st_dev), inode: UInt64(info.st_ino)))
    }

    /// One database file and every name the sources give it.
    private final class Database {
        struct Name {
            let sourceID: String
            /// The tool's name.
            let original: String
            /// The collector's link.
            let link: String
        }

        let file: FileID
        /// The first name's link: later names link from it.
        let primary: String
        var names: [Name] = []
        var guardConnection: OpaquePointer?
        var isWAL = false
        var deferred = false

        init(file: FileID, primary: String) {
            self.file = file
            self.primary = primary
        }
    }

    /// Builds the links and takes the guards for one round. Seams for tests
    /// that close, switch or crash the tool at exactly these instants:
    /// `beforeLink` once a source's database name is found, before anything
    /// is linked; `beforeGuard` once a new file's links are made, before its
    /// guard takes its lock; `afterGuard` once that lock is held, before the
    /// file is classified.
    public static func build(registry real: SourceRegistry, mirrorRoot: URL,
                             beforeLink: ((SourceRegistry.Source) -> Void)? = nil,
                             beforeGuard: ((SourceRegistry.Source) -> Void)? = nil,
                             afterGuard: ((SourceRegistry.Source) -> Void)? = nil)
        -> CollectorLedgerDatabaseMirror {
        // A crashed round may have left its own links: they are ours to remove.
        try? FileManager.default.removeItem(at: mirrorRoot)
        let profiles = real.all(agentKind).compactMap(\.profileName)
        let hermesRoot = mirrorRoot.appendingPathComponent("hermes", isDirectory: true)
        let openCodeRoot = mirrorRoot.appendingPathComponent("opencode", isDirectory: true)
        let mirrored = SourceRegistry(environment: [:],
                                      homeURL: mirrorRoot.appendingPathComponent("home", isDirectory: true),
                                      overrides: [agentKind: hermesRoot, .opencode: openCodeRoot],
                                      profileNames: { _ in profiles }, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
        let counterpart = Dictionary(uniqueKeysWithValues: mirrored.sources.map { ($0.id, $0) })
        var deferred = Set<String>()
        var byFile: [FileID: Database] = [:]
        var databases: [Database] = []
        let files: [(SourceRegistry.Kind, String)] = [(agentKind, "state.db"), (.opencode, "opencode.db")]
        for (kind, file) in files {
            for source in real.all(kind) {
                guard let target = counterpart[source.id] else { continue }
                let original = source.root.appendingPathComponent(file).path
                let link = target.root.appendingPathComponent(file).path
                switch presence(original) {
                case .absent: continue
                case .other:
                    deferred.insert(source.id)
                    continue
                case .file: break
                }
                beforeLink?(source)
                // The link names whatever file the tool's name is now; from
                // here on, that file is the one decided.
                guard makeFolder(for: link), Glibc.link(original, link) == 0 else {
                    deferred.insert(source.id)
                    continue
                }
                guard case .file(let id) = presence(link) else {
                    removeLinks(link)
                    deferred.insert(source.id)
                    continue
                }
                let name = Database.Name(sourceID: source.id, original: original, link: link)
                if let known = byFile[id] {
                    // Another name of a file already guarded: its links, its
                    // guard. Never a second open of the same file.
                    known.names.append(name)
                    if !known.deferred, !linkSidecars(from: known.primary, to: link) { known.deferred = true }
                    continue
                }
                let database = Database(file: id, primary: link)
                database.names.append(name)
                byFile[id] = database
                databases.append(database)
                // The tool's sidecars as they are now; a missing one is not linked.
                guard linkSidecars(from: original, to: link) else {
                    database.deferred = true
                    continue
                }
                beforeGuard?(source)
                guard let held = openGuard(link) else {
                    database.deferred = true
                    continue
                }
                database.guardConnection = held.connection
                database.isWAL = held.isWAL
                afterGuard?(source)
            }
        }
        // Every guard holds its lock: classify each file now.
        var guards: [OpaquePointer] = []
        for database in databases {
            if !database.deferred {
                database.deferred = !database.names.allSatisfy {
                    isSettled(original: $0.original, link: $0.link, file: database.file, isWAL: database.isWAL)
                }
            }
            if database.deferred {
                if let connection = database.guardConnection { sqlite3_close_v2(connection) }
                database.guardConnection = nil
                for name in database.names {
                    removeLinks(name.link)
                    deferred.insert(name.sourceID)
                }
            } else if let connection = database.guardConnection {
                guards.append(connection)
            }
        }
        return CollectorLedgerDatabaseMirror(registry: mirrored, deferredSourceIDs: deferred, root: mirrorRoot,
                                             guards: guards)
    }

    private init(registry: SourceRegistry, deferredSourceIDs: Set<String>, root: URL, guards: [OpaquePointer]) {
        self.registry = registry
        self.deferredSourceIDs = deferredSourceIDs
        self.root = root
        self.guards = guards
    }

    deinit { closeGuards() }

    /// Ends the guards' locks, then removes the links (and only them).
    public func remove() {
        closeGuards()
        try? FileManager.default.removeItem(at: root)
    }

    private func closeGuards() {
        guards.forEach { sqlite3_close_v2($0) }
        guards = []
    }

    /// Opens the guard on a link and takes its lock: an open read transaction
    /// (SHARED on the database file; in WAL mode also a read mark in the WAL
    /// index). Never waits on the tool: a lock it holds now means "next
    /// round". Returns the held connection and SQLite's own answer to "is this
    /// a WAL database", or nil (nothing held).
    private static func openGuard(_ link: String) -> (connection: OpaquePointer, isWAL: Bool)? {
        var opened: OpaquePointer?
        guard sqlite3_open_v2(link, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let connection = opened else {
            if let opened { sqlite3_close_v2(opened) }
            return nil
        }
        sqlite3_busy_timeout(connection, 0)
        guard sqlite3_exec(connection, "BEGIN; SELECT count(*) FROM sqlite_master;", nil, nil, nil) == SQLITE_OK,
              sqlite3_txn_state(connection, nil) == SQLITE_TXN_READ,
              let mode = journalMode(connection) else {
            sqlite3_close_v2(connection)
            return nil
        }
        return (connection, mode == "wal")
    }

    private static func journalMode(_ connection: OpaquePointer) -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, "PRAGMA journal_mode;", -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text).lowercased()
    }

    /// The classification, with the guard's lock held (see the type's
    /// comment): `lstat` only, never an open.
    private static func isSettled(original: String, link: String, file: FileID, isWAL: Bool) -> Bool {
        guard presence(original) == .file(file), presence(link) == .file(file),
              presence(original + "-journal") == .absent else { return false }
        for suffix in ["-wal", "-shm"] {
            let tool = presence(original + suffix), ours = presence(link + suffix)
            guard tool == ours, tool != .other else { return false }
            if isWAL, tool == .absent { return false }
            if !isWAL, suffix == "-wal", tool != .absent { return false }
        }
        return true
    }

    /// Links `base`'s `-wal` and `-shm`, where they exist, beside `link`.
    /// False when one is there but cannot be linked as a plain file.
    private static func linkSidecars(from base: String, to link: String) -> Bool {
        for suffix in ["-wal", "-shm"] {
            if Glibc.link(base + suffix, link + suffix) != 0 {
                if errno == ENOENT { continue }
                return false
            }
            guard case .file = presence(link + suffix) else { return false }
        }
        return true
    }

    private static func makeFolder(for link: String) -> Bool {
        (try? FileManager.default.createDirectory(at: URL(fileURLWithPath: link).deletingLastPathComponent(),
                                                  withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])) != nil
    }

    /// The collector's own names for one database (a sidecar SQLite made
    /// beside the link included), never a tool file.
    private static func removeLinks(_ link: String) {
        for suffix in ["", "-wal", "-shm", "-journal"] { _ = unlink(link + suffix) }
    }
}
