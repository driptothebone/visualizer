import Foundation
import SQLite3

/// The one-time, resumable history rebuild of the Hermes and OpenCode lanes
/// (s127). See docs/USAGE-LEDGER.md "History rebuild".
///
/// What it does, once per ledger (a versioned marker in `ledger_metadata`):
///
/// 1. pins the ledger's local installation (`adoptLocalInstallation`), ending
///    the host-name drift that registered one Mac three times;
/// 2. per Hermes profile, in ONE transaction: rewrites the profile's live day
///    facts under the local installation with the route classification
///    (merging copies written under drifted installations), writes the
///    history remainder `source now − live facts` as `hermes-history-v1:`
///    facts spread over each row's own active window, advances the baselines
///    to the source, drops the profile's resolved crossed-midnight notices and
///    stamps the profile done;
/// 3. re-ingests every OpenCode message under the local installation (message
///    rows are exact per day), deletes the duplicates earlier installations
///    wrote, and reclassifies what is left;
/// 4. stamps the ledger done.
///
/// Every step is idempotent: a crash or relaunch mid-run redoes only the
/// profiles/lanes not yet stamped, and a done profile is never touched again.
public enum UsageLedgerHistoryRebuild {
    public static let version = "s127.1"
    public static let markerKey = "history_rebuild"
    static let openCodeMarkerKey = "history_rebuild.opencode"

    /// A profile's done-marker key: a digest token, never the profile name.
    static func profileMarkerKey(profileID: String) -> String {
        "history_rebuild.hermes." + HermesLedgerCursorKey.profileNamespace(profileID: profileID)
    }

    public struct HermesProfileDatabase: Equatable, Sendable {
        public let profileID: String
        public let databasePath: String

        public init(profileID: String, databasePath: String) {
            self.profileID = profileID
            self.databasePath = databasePath
        }
    }

    public struct Outcome: Equatable, Sendable {
        public var localInstallationID: String = ""
        public var alreadyComplete = false
        public var completed = false
        public var cancelled = false
        public var hermesProfilesRebuilt: [String] = []
        public var hermesProfilesFailed: [String] = []
        public var historyFacts = 0
        public var historyTokens: Int64 = 0
        public var rewrittenLiveFacts = 0
        public var deletedDuplicateFacts = 0
        public var openCodeWindows = 0
        public var openCodeWindowsFailed = 0
        public var openCodeFactsWritten = 0
        /// #150: an unfinished rebuild was not retried because nothing it
        /// reads has changed since its last attempt (or only database stamps
        /// moved, no pending source became usable and the last attempt was
        /// less than `retryIntervalMilliseconds` ago). No history was read
        /// and nothing was written; at most a source's schema or first
        /// message was looked at.
        public var deferredUnchanged = false

        public init() {}
    }

    /// #150: the throttle for changing-but-still-unusable inputs, and the
    /// maximum backoff for transient failures. Transient retries start at
    /// 30 seconds and remain eligible forever; deterministic failures wait
    /// for changed inputs (see `HistoryRebuildAttempts`).
    public static let retryIntervalMilliseconds: Int64 = 5 * 60 * 1000

    /// Every Hermes profile database on disk — including retired profiles the
    /// live roster no longer shows, because their usage is still history. The
    /// profile id preserves the directory name's case, exactly as registry
    /// discovery names it; `default` is the root `~/.hermes/state.db`.
    public static func discoverHermesProfiles(hermesRoot: URL) -> [HermesProfileDatabase] {
        let fm = FileManager.default
        var found: [HermesProfileDatabase] = []
        let profilesURL = hermesRoot.appendingPathComponent("profiles", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(
            at: profilesURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries {
                let name = entry.lastPathComponent
                guard !name.isEmpty, name != "default" else { continue }
                let database = entry.appendingPathComponent("state.db")
                if fm.fileExists(atPath: database.path) {
                    found.append(HermesProfileDatabase(profileID: name, databasePath: database.path))
                }
            }
        }
        let root = hermesRoot.appendingPathComponent("state.db")
        if fm.fileExists(atPath: root.path) {
            found.append(HermesProfileDatabase(profileID: "default", databasePath: root.path))
        }
        return found.sorted { $0.profileID < $1.profileID }
    }

    private static func openCodeMarker(sourceID: String?) -> String {
        sourceID.map { openCodeMarkerKey + "." + HermesLedgerCursorKey.profileNamespace(profileID: $0) } ?? openCodeMarkerKey
    }
    public static func hermesIsReady(profileID: String, store: UsageLedgerStore) throws -> Bool {
        try store.metadataValue(forKey: profileMarkerKey(profileID: profileID)) == version
    }
    public static func openCodeIsReady(sourceID: String? = nil, store: UsageLedgerStore) throws -> Bool {
        try store.metadataValue(forKey: openCodeMarker(sourceID: sourceID)) == version
    }

    public static func isComplete(store: UsageLedgerStore) throws -> Bool {
        try store.metadataValue(forKey: markerKey) == version
    }

    public static func run(
        store: UsageLedgerStore,
        hermesProfiles: [HermesProfileDatabase],
        openCodeDatabasePath: String?,
        proposedInstallationID: String,
        machineID: String,
        nowMs: Int64,
        openCodeSourceID: String? = nil,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current,
        hermesCaps: HermesLedgerHistoryCaps = .default,
        openCodeCaps: OpenCodeLedgerSweepCaps = historyOpenCodeCaps,
        isCancelled: () -> Bool = { false }
    ) throws -> Outcome {
        var outcome = Outcome()
        outcome.localInstallationID = try store.adoptLocalInstallation(
            proposedInstallationID: proposedInstallationID,
            machineID: machineID,
            createdAtMs: nowMs
        )
        let local = outcome.localInstallationID
        let ledgerDone = try isComplete(store: store)
        let sourceMarker = openCodeMarker(sourceID: openCodeSourceID)
        // nil means this caller did not request the OpenCode lane; an explicit
        // missing database is different and must never acquire a ready marker.
        let openCodeDone = openCodeDatabasePath == nil ? true : try store.metadataValue(forKey: sourceMarker) == version
        var pending: Set<String> = []
        for profile in hermesProfiles
        where try store.metadataValue(forKey: profileMarkerKey(profileID: profile.profileID)) != version {
            pending.insert(profile.profileID)
        }
        for profile in hermesProfiles {
            if isCancelled() { outcome.cancelled = true; return outcome }
            try store.refreshHermesAttribution(databasePath: profile.databasePath, profileID: profile.profileID, installationID: local)
        }
        // The fast path of every later launch: nothing to do, nothing read.
        if ledgerDone && openCodeDone && pending.isEmpty {
            outcome.alreadyComplete = true
            outcome.completed = true
            return outcome
        }
        // #150: an unfinished rebuild (an OpenCode database that is missing or
        // empty, a profile whose history read failed) used to redo all of the
        // below on EVERY 30-second ledger round: every profile's history read,
        // every live day fact and every OpenCode fact read back and digested.
        // Its outcome depends on these inputs only, so it runs again when one
        // moved and a pending source became usable (an OpenCode database's
        // first message, a repaired profile), when a lock or I/O failure has
        // lifted, and otherwise at most once per `retryIntervalMilliseconds`.
        let attemptKey = HistoryRebuildAttempts.Key(
            ledger: store.path + "\u{1F}" + String(ledgerFileNumber(store)),
            installationID: local,
            profileDatabases: hermesProfiles.map { $0.profileID + "\u{1F}" + $0.databasePath },
            openCodeDatabasePath: openCodeDatabasePath,
            openCodeSourceID: openCodeSourceID
        )
        let attemptInputs = HistoryRebuildAttempts.Inputs(
            ledgerDone: ledgerDone,
            openCodeDone: openCodeDone,
            pending: pending.sorted(),
            profileSignatures: hermesProfiles.map { SourceSignature.of($0.databasePath) },
            openCodeSignature: openCodeDatabasePath.flatMap { SourceSignature.of($0) }
        )
        if HistoryRebuildAttempts.shared.defers(
            attemptKey, attemptInputs, hermesProfiles: hermesProfiles,
            openCodeDatabasePath: openCodeDatabasePath, nowMs: nowMs
        ) {
            outcome.deferredUnchanged = true
            return outcome
        }
        SettledWork.shared.add(.historyRebuildPasses)
        let installations = try store.installationIDs()
        var hermesFailures: [String: HistoryRebuildAttempts.HermesFailure] = [:]
        var openCodeState = HistoryRebuildAttempts.OpenCodeState.settled

        // MARK: Hermes
        var sources: [HermesLedgerHistorySource] = []
        if !pending.isEmpty {
            // Every profile is read (not only the pending ones): which copy of
            // a row cloned into two profiles owns its history must not depend
            // on which profiles happen to be pending.
            for profile in hermesProfiles {
                if isCancelled() { outcome.cancelled = true; return outcome }
                switch HermesLedgerHistoryReader.read(
                    databasePath: profile.databasePath,
                    profileID: profile.profileID,
                    caps: hermesCaps,
                    isCancelled: isCancelled
                ) {
                case .success(let source): sources.append(source)
                case .failure(.cancelled): outcome.cancelled = true; return outcome
                case .failure(let failure):
                    if pending.contains(profile.profileID) {
                        outcome.hermesProfilesFailed.append(profile.profileID)
                        hermesFailures[profile.profileID] = HistoryRebuildAttempts.disposition(
                            of: failure, databasePath: profile.databasePath
                        )
                    }
                }
            }
        }
        let owners = HermesLedgerHistoryPlanner.historyOwners(sources)
        // #150: the live facts are read only for a profile still to rebuild or
        // the ledger's own first pass; an OpenCode-only retry never needs them.
        var liveByProfile: [String: [UsageLedgerFact]] = [:]
        if !pending.isEmpty || !ledgerDone {
            SettledWork.shared.add(.historyLiveFactReads)
            let liveFacts = try store.dayFacts(
                measurementSources: HermesLedgerMeasurementSource.all,
                eventIDPrefix: HermesLedgerHistoryPlanner.liveEventPrefix
            )
            for fact in liveFacts { liveByProfile[fact.profileID ?? "", default: []].append(fact) }
        }

        for source in sources where pending.contains(source.profileID) {
            if isCancelled() { outcome.cancelled = true; return outcome }
            let marker = profileMarkerKey(profileID: source.profileID)
            let plan = try HermesLedgerHistoryPlanner.plan(
                source: source,
                owners: owners,
                liveFacts: liveByProfile[source.profileID] ?? [],
                installations: installations,
                localInstallationID: local,
                cursorLookup: { try store.cursor(adapterID: HermesLedgerCursorKey.adapterID, cursorID: $0) },
                nowMs: nowMs,
                pricing: pricing
            )
            let namespace = HermesLedgerCursorKey.profileNamespace(profileID: source.profileID)
            try store.commitRebuild(UsageLedgerRebuildBatch(
                deleteEventIDRanges: [(
                    HermesLedgerMeasurementSource.sessionModelUsage,
                    HermesLedgerHistoryPlanner.historyEventNamespace(profileID: source.profileID)
                )],
                deleteFacts: plan.deletedFacts,
                facts: plan.rewrittenLiveFacts + plan.historyFacts,
                cursors: plan.cursors,
                // The crossed-midnight notices of this profile's per-model keys
                // are now attributed (as estimated history), so they no longer
                // mark a day as a lower bound.
                deleteCoverageCursorRanges: [(
                    HermesLedgerMeasurementSource.sessionModelUsage,
                    HermesLedgerCursorKey.modelUsagePrefix + namespace
                )],
                metadata: [(marker, version)]
            ))
            outcome.hermesProfilesRebuilt.append(source.profileID)
            outcome.historyFacts += plan.historyFacts.count
            outcome.historyTokens += plan.historyTokens
            outcome.rewrittenLiveFacts += plan.rewrittenLiveFacts.count
            outcome.deletedDuplicateFacts += plan.deletedFacts.count
        }

        var final = UsageLedgerRebuildBatch()
        if !ledgerDone {
            // Live facts of profiles not rebuilt (unreadable right now, or no
            // longer on disk) keep their numbers and are only reclassified, so
            // the live lanes can resume. An unreadable profile stays pending
            // and is rebuilt on a later launch.
            for (profileID, facts) in liveByProfile {
                if try store.metadataValue(forKey: profileMarkerKey(profileID: profileID)) == version { continue }
                for fact in facts {
                    let moved = HermesLedgerHistoryPlanner.rehomed(fact, localInstallationID: local, pricing: pricing)
                    if let rewritten = moved.fact { final.facts.append(rewritten) }
                    if let deleted = moved.deleted { final.deleteFacts.append(deleted) }
                }
            }
            outcome.rewrittenLiveFacts += final.facts.count
        }

        // MARK: OpenCode
        if !openCodeDone {
            var complete = true
            if let path = openCodeDatabasePath, FileManager.default.fileExists(atPath: path) {
                let earliestMessage = earliestOpenCodeMessage(databasePath: path)
                if case .message(let earliest) = earliestMessage {
                    var windowStart = AccountingCalendar.dayKey(forMs: earliest)
                    let today = AccountingCalendar.dayKey(forMs: nowMs)
                    let span = DomainTiming.OpenCode.ledgerWindowDays
                    while windowStart <= today {
                        if isCancelled() { outcome.cancelled = true; return outcome }
                        let windowEnd = min(AccountingCalendar.dayKey(windowStart, shiftedByDays: span - 1) ?? today, today)
                        let sweep = OpenCodeLedgerIngestion.sweep(
                            databasePath: path,
                            fromDayKey: windowStart,
                            throughDayKey: windowEnd,
                            observedAtMs: nowMs,
                            caps: openCodeCaps,
                            isCancelled: isCancelled
                        )
                        outcome.openCodeWindows += 1
                        if sweep.origin == .fresh {
                            let receipt = try OpenCodeLedgerIngestion.ingest(
                                sweep: sweep, installationID: local, store: store
                            )
                            outcome.openCodeFactsWritten += receipt.committed
                        } else {
                            // A partial or unreadable window is retried on a
                            // later launch rather than stamped as history.
                            outcome.openCodeWindowsFailed += 1
                            complete = false
                            // Only schema/row/byte-cap outcomes are stable.
                            // A timeout, lock or I/O failure is never a
                            // lifetime negative cache entry.
                            let stable = sweep.origin == .schemaDrift
                                || (sweep.origin == .partial && !sweep.timedOut)
                            if !stable || openCodeState == .windowsFailed {
                                openCodeState = .windowsFailed
                            } else {
                                openCodeState = .windowsStable
                            }
                        }
                        guard let next = AccountingCalendar.dayKey(windowEnd, shiftedByDays: 1) else { break }
                        windowStart = next
                    }
                } else {
                    complete = false
                    // Empty is a settled answer (nothing to ingest until a
                    // message arrives); unreadable (a lock, an I/O error) is
                    // retried even when no stamp moved.
                    openCodeState = earliestMessage == .unreadable ? .unreadable : .empty
                }
            }
            if openCodeDatabasePath.map({ FileManager.default.fileExists(atPath: $0) }) != true { complete = false }
            if openCodeSourceID == nil {
                // Deduplication and reclassification are safe on their own (a
                // duplicate is only removed when the local installation holds the
                // same message), so they run even when a window must be retried.
                let cleanup = try openCodeCleanup(
                    store: store, localInstallationID: local, moveToLocal: complete, pricing: pricing
                )
                final.deleteFacts += cleanup.deleteFacts
                final.facts += cleanup.facts
                outcome.deletedDuplicateFacts += cleanup.deleteFacts.count
                outcome.rewrittenLiveFacts += cleanup.facts.count
            }
            if complete { final.metadata.append((sourceMarker, version)) }
        }

        if !ledgerDone { final.metadata.append((markerKey, version)) }
        if !final.isEmpty { try store.commitRebuild(final) }
        outcome.completed = true
        // Remembered only for an attempt that ran to its end: a cancelled or
        // failed one is retried on the next round, as before. The markers are
        // the ones this attempt left; the stamps the ones it started from, so
        // a database written during the attempt is read again.
        // Failures a later try can get past (a lock, an I/O error) are kept
        // with it, so they are retried even when no stamp has moved.
        HistoryRebuildAttempts.shared.record(attemptKey, HistoryRebuildAttempts.Inputs(
            ledgerDone: try isComplete(store: store),
            openCodeDone: openCodeDatabasePath == nil ? true : try store.metadataValue(forKey: sourceMarker) == version,
            pending: Set(try hermesProfiles.map(\.profileID).filter {
                try store.metadataValue(forKey: profileMarkerKey(profileID: $0)) != version
            }).sorted(),
            profileSignatures: attemptInputs.profileSignatures,
            openCodeSignature: attemptInputs.openCodeSignature
        ), startedFrom: attemptInputs, hermesFailures: hermesFailures, openCode: openCodeState, nowMs: nowMs)
        return outcome
    }

    static func ledgerFileNumber(_ store: UsageLedgerStore) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: store.path))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    }

    /// Caps for one HISTORY window of the OpenCode lane: the live caps are
    /// sized for a three-second tick; a one-time rebuild may read a whole week
    /// of a busy database, so every bound is widened (still bounded).
    public static let historyOpenCodeCaps = OpenCodeLedgerSweepCaps(
        maximumSessionsPerPage: 64,
        maximumPages: 2_000,
        maximumMessageRowsPerSession: 200_000,
        maximumDecodedBytes: 512 * 1024 * 1024,
        maximumDurationMilliseconds: 300_000
    )

    /// After the local re-ingest: an OpenCode fact under ANOTHER installation
    /// whose message the local installation now holds (same session, same
    /// message instant) is a duplicate and is deleted; anything else keeps its
    /// numbers, is reclassified by the route rule and — once every window was
    /// re-ingested, so no message it describes can come back under a local
    /// event id — is moved to the local installation.
    static func openCodeCleanup(
        store: UsageLedgerStore,
        localInstallationID: String,
        moveToLocal: Bool,
        pricing: UsageLedgerPricingSnapshot
    ) throws -> UsageLedgerRebuildBatch {
        SettledWork.shared.add(.openCodeCleanupReads)
        let facts = try store.dayFacts(
            measurementSources: OpenCodeLedgerMeasurementSource.all,
            eventIDPrefix: "ocmsg-"
        )
        struct MessageKey: Hashable { let session: String; let at: Int64 }
        let local = Set(facts.filter { $0.installationID == localInstallationID }.map {
            MessageKey(session: $0.childSessionID ?? "", at: $0.sourceAtMs)
        })
        var batch = UsageLedgerRebuildBatch()
        for fact in facts {
            if fact.installationID != localInstallationID,
               local.contains(MessageKey(session: fact.childSessionID ?? "", at: fact.sourceAtMs)) {
                batch.deleteFacts.append(UsageLedgerFactKey(fact))
                continue
            }
            let moved = HermesLedgerHistoryPlanner.rehomed(
                fact,
                localInstallationID: moveToLocal ? localInstallationID : fact.installationID,
                pricing: pricing
            )
            if let rewritten = moved.fact { batch.facts.append(rewritten) }
            if let deleted = moved.deleted { batch.deleteFacts.append(deleted) }
        }
        return batch
    }

    /// What a read-only look at an OpenCode database's first message found.
    enum EarliestMessage: Equatable {
        /// The first message instant (ms since 1970).
        case message(Int64)
        /// Readable, and no usable message (yet): the missing-table and
        /// not-a-database cases too, which only a change to the file repairs.
        case empty
        /// A lock or an I/O failure: a later try can read it.
        case unreadable
    }

    /// Cheap readiness after the expensive retry budget. Reads at most one
    /// constant per table, with no aggregate, payload decode or write lock.
    /// In particular this must not use BEGIN IMMEDIATE: the inputs are read-only.
    static func openCodeReadIsReady(databasePath: String) -> Bool {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard opened == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        for sql in ["SELECT 1 FROM session LIMIT 1;", "SELECT 1 FROM message LIMIT 1;"] {
            var statement: OpaquePointer?
            let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
            guard prepared == SQLITE_OK, let ready = statement else {
                if let statement { sqlite3_finalize(statement) }
                return false
            }
            let stepped = sqlite3_step(ready)
            sqlite3_finalize(ready)
            guard stepped == SQLITE_ROW || stepped == SQLITE_DONE else { return false }
        }
        return true
    }

    /// The first message instant in an OpenCode database, read-only. One
    /// aggregate over the `message` table.
    static func earliestOpenCodeMessage(databasePath: String) -> EarliestMessage {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard opened == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return SQLiteFailureCode(code: opened).isTransient ? .unreadable : .empty
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, Int32(DomainTiming.OpenCode.databaseBusyTimeoutMilliseconds))
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT min(time_created) FROM message WHERE time_created > 0;", -1, &statement, nil)
        guard prepared == SQLITE_OK, let ready = statement else {
            if let statement { sqlite3_finalize(statement) }
            return SQLiteFailureCode(code: prepared).isTransient ? .unreadable : .empty
        }
        defer { sqlite3_finalize(ready) }
        let stepped = sqlite3_step(ready)
        guard stepped == SQLITE_ROW else {
            return stepped != SQLITE_DONE && SQLiteFailureCode(code: stepped).isTransient ? .unreadable : .empty
        }
        guard sqlite3_column_type(ready, 0) != SQLITE_NULL else { return .empty }
        let value = sqlite3_column_int64(ready, 0)
        // Milliseconds since 1970, inside the accounting calendar's range.
        guard value > 0, value < 4_102_444_800_000 else { return .empty }
        return .message(value)
    }
}

/// #150: the last finished attempt of each unfinished history rebuild, by
/// ledger file, installation and request. In memory only: every launch tries
/// once.
///
/// An attempt is retried when something it depends on moved, or when it
/// failed in a way a later try can get past. Never when it ended in a state
/// only a change can leave (an empty OpenCode database, a profile database
/// that is not a database, a history too large for its caps): that waits.
final class HistoryRebuildAttempts: @unchecked Sendable {
    struct Key: Hashable {
        let ledger: String
        let installationID: String
        let profileDatabases: [String]
        let openCodeDatabasePath: String?
        let openCodeSourceID: String?
    }

    /// Everything the slow path's outcome depends on that can change while
    /// the app runs: the markers it reads, and each source database's file and
    /// WAL stamp (absent is nil).
    struct Inputs: Equatable {
        let ledgerDone: Bool
        let openCodeDone: Bool
        let pending: [String]
        let profileSignatures: [SourceSignature?]
        let openCodeSignature: SourceSignature?

        /// The same markers and the same databases present; at most their
        /// stamps differ.
        func sameShape(as other: Inputs) -> Bool {
            ledgerDone == other.ledgerDone && openCodeDone == other.openCodeDone && pending == other.pending
                && profileSignatures.map { $0 == nil } == other.profileSignatures.map { $0 == nil }
                && (openCodeSignature == nil) == (other.openCodeSignature == nil)
        }
    }

    /// Why a pending Hermes profile's history could not be read.
    enum HermesFailure: Equatable {
        /// A lock or an I/O failure: retried without a stamp change.
        case transient
        /// The file is not a database or lacks the schema: a change to it
        /// may repair it, so a moved stamp is looked at (schema only).
        case repairable
        /// More rows than the cap allows: unchanged inputs cannot recover.
        case oversized
    }

    /// What an unfinished OpenCode lane waits for.
    enum OpenCodeState: Equatable {
        /// Nothing to watch: finished, not requested or no database yet (a
        /// database appearing is a change of shape).
        case settled
        /// Readable with no usable message yet: waits for the first one.
        case empty
        /// Locked or failing I/O: retried without a stamp change.
        case unreadable
        /// A window hit a transient failure (including a wall-time limit).
        case windowsFailed
        /// A window hit a deterministic schema/row/byte cap failure.
        case windowsStable
    }

    /// Transient failures remain retryable for the lifetime of the process.
    /// 30, 60, 120, 240, then 300 seconds between looks (never per round).
    static func retryGap(retries: Int) -> Int64 {
        min(30_000 * (Int64(1) << min(max(0, retries), 4)),
            UsageLedgerHistoryRebuild.retryIntervalMilliseconds)
    }
    /// After this many expensive retries, a window must first pass a cheap
    /// read-only readiness check. This is a work budget, not a retry limit.
    static let maximumWindowRetries = 6

    static let shared = HistoryRebuildAttempts()

    private struct Attempt {
        var inputs: Inputs
        var atMs: Int64
        /// Tries since the stamps last moved (probes included).
        var retries: Int
        var hermesFailures: [String: HermesFailure]
        var openCode: OpenCodeState
    }

    private let lock = NSLock()
    private var attempts: [Key: Attempt] = [:]

    /// Row caps are deterministic; wall-time limits are not (scheduling,
    /// transient I/O and locks can consume a reader's elapsed-time budget).
    static func disposition(of failure: HermesLedgerHistoryReadFailure, databasePath: String) -> HermesFailure {
        switch failure {
        case .rowCapExceeded: return .oversized
        case .cancelled, .timedOut: return .transient
        case .unopenable, .schemaDrift, .queryFailed:
            SettledWork.shared.add(.historyRebuildProbes)
            // Readable now (a lock that has just lifted) retries like a lock.
            switch HermesLedgerHistoryReader.availability(databasePath: databasePath) {
            case .ready, .transient: return .transient
            case .permanent: return .repairable
            }
        }
    }

    /// Unchanged inputs: deferred, except a failure a later try can get past,
    /// which is looked at again (cheaply) and, once it is readable, run. A
    /// marker that moved or a source database that appeared or went away:
    /// run now. Stamps of the same files moved: run now when a pending source
    /// became usable (an OpenCode database's first message, a repaired
    /// profile), otherwise at most once per `retryIntervalMilliseconds`.
    func defers(
        _ key: Key,
        _ inputs: Inputs,
        hermesProfiles: [UsageLedgerHistoryRebuild.HermesProfileDatabase],
        openCodeDatabasePath: String?,
        nowMs: Int64
    ) -> Bool {
        lock.lock()
        let found = attempts[key]
        lock.unlock()
        guard let last = found else { return false }
        let unchanged = last.inputs == inputs
        guard unchanged || last.inputs.sameShape(as: inputs) else { return false }
        let elapsed = nowMs - last.atMs

        func profile(_ id: String) -> (index: Int, path: String)? {
            hermesProfiles.firstIndex { $0.profileID == id }.map { ($0, hermesProfiles[$0].databasePath) }
        }

        if unchanged {
            let windowsRetryable = last.openCode == .windowsFailed
            let transient = last.hermesFailures.values.contains(.transient) || last.openCode == .unreadable
            guard windowsRetryable || transient else { return true }
            let gap = Self.retryGap(retries: last.retries)
            guard elapsed >= 0, elapsed >= gap else { return true }
            var usable = windowsRetryable && last.retries < Self.maximumWindowRetries
            for (id, failure) in last.hermesFailures where failure == .transient {
                guard let found = profile(id) else { usable = true; continue }
                SettledWork.shared.add(.historyRebuildProbes)
                if HermesLedgerHistoryReader.availability(databasePath: found.path) != .transient { usable = true }
            }
            if last.openCode == .unreadable || (windowsRetryable && last.retries >= Self.maximumWindowRetries) {
                if let path = openCodeDatabasePath {
                    SettledWork.shared.add(.historyRebuildProbes)
                    if UsageLedgerHistoryRebuild.openCodeReadIsReady(databasePath: path) { usable = true }
                } else {
                    usable = true
                }
            }
            if usable { return false }
            lock.lock()
            attempts[key]?.retries += 1
            attempts[key]?.atMs = nowMs
            lock.unlock()
            return true
        }

        // Only stamps moved. A source that became usable is read at the
        // ledger's normal cadence; the rest of the pending work waits.
        if last.openCode == .empty || last.openCode == .unreadable,
           let path = openCodeDatabasePath, last.inputs.openCodeSignature != inputs.openCodeSignature {
            SettledWork.shared.add(.historyRebuildProbes)
            if case .message = UsageLedgerHistoryRebuild.earliestOpenCodeMessage(databasePath: path) { return false }
        }
        for (id, failure) in last.hermesFailures where failure != .oversized {
            guard let found = profile(id),
                  last.inputs.profileSignatures[found.index] != inputs.profileSignatures[found.index] else { continue }
            SettledWork.shared.add(.historyRebuildProbes)
            if HermesLedgerHistoryReader.availability(databasePath: found.path) == .ready { return false }
        }
        return elapsed >= 0 && elapsed < UsageLedgerHistoryRebuild.retryIntervalMilliseconds
    }

    /// `startedFrom`: the inputs the finished attempt began with. When they
    /// equal the previous attempt's, this was a retry without a stamp change
    /// and counts as one more.
    func record(
        _ key: Key,
        _ inputs: Inputs,
        startedFrom: Inputs,
        hermesFailures: [String: HermesFailure],
        openCode: OpenCodeState,
        nowMs: Int64
    ) {
        lock.lock(); defer { lock.unlock() }
        if attempts.count >= 256 { attempts.removeAll() }
        let retries = attempts[key].map { $0.inputs == startedFrom ? $0.retries + 1 : 0 } ?? 0
        attempts[key] = Attempt(
            inputs: inputs, atMs: nowMs, retries: retries, hermesFailures: hermesFailures, openCode: openCode
        )
    }
}
