import Foundation

/// Serial, source-owned ledger collection. No live-session rows, provider
/// visibility or gateway state participate. The app invokes this on its ledger
/// actor, so history baseline rewrites never race a live commit.
public enum RegistryLedgerIngestion {
    public struct Outcome: Sendable {
        public var readySources: Set<String> = []
        public var failedSources: Set<String> = []
        public var committed = false
        public var installationID = ""
        /// #244: the Hermes profiles whose usage is not being read, with the
        /// reason and the time of their last successful read. Recorded in the
        /// ledger, so reports and `doctor` state it too.
        public var hermesStalls: [HermesLedgerStall] = []
    }
    /// `hermesCaps` is the bound of one profile read; a test lowers it to
    /// reach a cap with a small fixture. `hermesProfilesAreComplete` is false
    /// when the registry leaves out profiles that exist (the Linux collector
    /// defers a busy database), so their stall records are kept.
    public static func run(registry: SourceRegistry, store: UsageLedgerStore,
                           proposedInstallationID: String, machineID: String, nowMs: Int64,
                           hermesCaps: HermesLedgerSweepCaps = .default,
                           hermesProfilesAreComplete: Bool = true,
                           isCancelled: () -> Bool = { false }) throws -> Outcome {
        var result = Outcome()
        // #244: what this round learned about each profile. A profile the
        // round did not look at (unchanged, or waiting to be retried) has no
        // entry and keeps the record it has.
        var hermesObserved: [String: HermesLedgerStalls.Observation] = [:]
        let profiles = registry.all(.hermes).filter { source in
            FileManager.default.fileExists(atPath: source.root.appendingPathComponent("state.db").path)
        }
        let databases = profiles.map {
            UsageLedgerHistoryRebuild.HermesProfileDatabase(profileID: $0.profileName ?? "default", databasePath: $0.root.appendingPathComponent("state.db").path)
        }
        let openCodes = registry.all(.opencode)
        let primary = registry.primary(.opencode)
        let rebuild = try UsageLedgerHistoryRebuild.run(store: store, hermesProfiles: databases,
            openCodeDatabasePath: primary.root.appendingPathComponent("opencode.db").path,
            proposedInstallationID: proposedInstallationID, machineID: machineID, nowMs: nowMs, isCancelled: isCancelled)
        result.installationID = rebuild.localInstallationID
        result.committed = !rebuild.hermesProfilesRebuilt.isEmpty || rebuild.openCodeFactsWritten > 0
        guard !isCancelled() else { return result }
        // The ledger's own file number joins every skip key: a replaced or
        // restored ledger never inherits "already ingested".
        let ledgerFile = ((try? FileManager.default.attributesOfItem(atPath: store.path))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        // #150: which profiles have anything to read is decided BEFORE a write
        // transaction is opened, so a round where no database moved takes no
        // ledger write lock at all (it used to open and commit an empty one).
        var changed: [(source: SourceRegistry.Source, profileID: String, databasePath: String,
                       signature: SourceSignature?, skipKey: String)] = []
        for source in profiles {
            let profileID = source.profileName ?? "default"
            guard try UsageLedgerHistoryRebuild.hermesIsReady(profileID: profileID, store: store) else {
                hermesObserved[profileID] = .failed(.historyPending)
                result.failedSources.insert(source.id); continue
            }
            result.readySources.insert(source.id)
            let databasePath = source.root.appendingPathComponent("state.db").path
            // An idle profile's database is byte-for-byte unchanged between
            // rounds; sweeping and planning all of it anyway was a quarter of
            // Visualizer's idle CPU (1.5.10). Skip when the database and its
            // WAL look identical to the last successful ingest of this exact
            // ledger. In memory only, so every launch sweeps once.
            let signature = SourceSignature.of(databasePath)
            let skipKey = store.path + "\u{1F}\(ledgerFile)\u{1F}" + result.installationID + "\u{1F}" + profileID
            if let signature, UnchangedSources.shared.defers(skipKey, signature, nowMs: nowMs),
               !HermesIncrementalLedgerReader.shared.needsReconcile(scope: skipKey, now: Date(timeIntervalSince1970: Double(nowMs)/1000)) { continue }
            changed.append((source, profileID, databasePath, signature, skipKey))
        }
        // Skip signatures and settled baselines are remembered only once the
        // round's single commit has landed: a rolled-back round must never
        // mark a profile ingested.
        var pendingSkips: [(String, SourceSignature)] = []
        var settledBatches: [HermesLedgerSettledKeys.Batch] = []
        var sourceReads: [HermesIncrementalLedgerReader.Read] = []
        if !changed.isEmpty {
            try store.batched {
            for item in changed {
                let source = item.source
                let profileID = item.profileID
                let databasePath = item.databasePath
                SettledWork.shared.add(.profileSweeps)
                let sourceRead = HermesIncrementalLedgerReader.shared.read(databasePath: databasePath,
                    profileID: profileID, observedAtMs: nowMs, scope: item.skipKey, caps: hermesCaps,
                    isCancelled: isCancelled)
                let sweep = sourceRead.sweep
                guard sweep.isCommitEligible, !isCancelled() else {
                    // A cancelled round says nothing about the source.
                    if !isCancelled(), let reason = HermesLedgerStallReason.of(sweep) {
                        hermesObserved[profileID] = .failed(reason)
                    }
                    result.failedSources.insert(source.id)
                    if let signature = item.signature {
                        UnchangedSources.shared.retry(item.skipKey, signature, nowMs: nowMs)
                    }
                    continue
                }
                do {
                    // #150: a row whose baseline already equals what this sweep
                    // read is not looked up or planned again.
                    let settled = HermesLedgerSettledKeys.shared.batch(scope: item.skipKey)
                    if !sweep.isIncremental || !sweep.sessions.isEmpty || !sweep.modelRows.isEmpty {
                        let receipt = try HermesLedgerIngestion.ingest(sweep: sweep, installationID: result.installationID,
                                                                       store: store, settled: settled)
                        result.committed = result.committed || receipt.committed
                    }
                    hermesObserved[profileID] = .read
                    sourceReads.append(sourceRead)
                    settledBatches.append(settled)
                    // Re-stat after the read: a write during the sweep changes
                    // the signature, so the next round still sees it.
                    if let signature = item.signature, SourceSignature.of(databasePath) == signature {
                        pendingSkips.append((item.skipKey, signature))
                    }
                } catch {
                    hermesObserved[profileID] = .failed(.writeFailed)
                    result.failedSources.insert(source.id)
                    if let signature = item.signature {
                        UnchangedSources.shared.retry(item.skipKey, signature, nowMs: nowMs)
                    }
                }
            }
            }
        }
        // #244: a profile that cannot be read is recorded with its reason
        // (and cleared once it is read again), so the usage it lacks is
        // stated wherever usage is shown instead of silently missing. Best
        // effort: failing to record must never fail the round itself.
        let stallScope = store.path + "\u{1F}\(ledgerFile)"
        result.hermesStalls = (try? HermesLedgerStalls.reconcile(
            store: store, profileIDs: profiles.map { $0.profileName ?? "default" },
            observed: hermesObserved, scope: stallScope, nowMs: nowMs,
            profilesAreComplete: hermesProfilesAreComplete
        )) ?? HermesLedgerStalls.current(store: store)
        // A nested batch only releases a savepoint. Its caller can still roll
        // back both facts and cursors: neither source nor row memos may learn it.
        if store.isAutocommitting {
            for (key, signature) in pendingSkips { UnchangedSources.shared.record(key, signature) }
            for batch in settledBatches { batch.commit() }
            for read in sourceReads { HermesIncrementalLedgerReader.shared.commit(read) }
        }
        // #168: a bounded share of the one-off repair: facts recorded with no
        // project take the project their session's recorded folder resolves
        // to now. Once every profile is done it only reads its markers.
        let ready = profiles.filter { result.readySources.contains($0.id) }
            .map { (profileID: $0.profileName ?? "default", databasePath: $0.root.appendingPathComponent("state.db").path) }
        if store.isAutocommitting, HermesProjectRepair.hasWork(store: store, profileIDs: ready.map(\.profileID)) {
            guard !isCancelled() else { return result }
            if let repair = try? HermesProjectRepair.run(store: store, profiles: ready, installationID: result.installationID,
                                                         isCancelled: isCancelled) {
                if repair.rowsMoved > 0 { result.committed = true }
                if repair.cancelled { return result }
            }
        }
        let today = AccountingCalendar.dayKey(forMs: nowMs)
        let start = AccountingCalendar.dayKey(today, shiftedByDays: -(DomainTiming.OpenCode.ledgerWindowDays - 1)) ?? today
        for source in openCodes {
            guard !isCancelled() else { return result }
            let path = source.root.appendingPathComponent("opencode.db").path
            guard FileManager.default.fileExists(atPath: path) else { continue }
            // Every database gets a path-derived marker, including primary.
            // The legacy primary marker could mean "absent" in old releases;
            // it is migration metadata, never proof this source was rebuilt.
            let sourceID: String? = path
            do {
                let history = try UsageLedgerHistoryRebuild.run(store: store, hermesProfiles: [], openCodeDatabasePath: path,
                    proposedInstallationID: result.installationID, machineID: machineID, nowMs: nowMs,
                    openCodeSourceID: sourceID, isCancelled: isCancelled)
                result.committed = result.committed || history.openCodeFactsWritten > 0
            } catch { result.failedSources.insert(source.id); continue }
            guard try UsageLedgerHistoryRebuild.openCodeIsReady(sourceID: sourceID, store: store) else {
                result.failedSources.insert(source.id); continue
            }
            result.readySources.insert(source.id)
            // #150: the Hermes rule for OpenCode too. A database (and WAL) that
            // looks exactly as it did at this window's last successful ingest
            // into this ledger holds no new message, so it is not swept again.
            // The window's days join the key, so a new day re-reads once.
            let signature = SourceSignature.of(path)
            let skipKey = "opencode\u{1F}" + store.path + "\u{1F}\(ledgerFile)\u{1F}" + result.installationID
                + "\u{1F}" + path + "\u{1F}" + start + "\u{1F}" + today
            if let signature, UnchangedSources.shared.defers(skipKey, signature, nowMs: nowMs) { continue }
            SettledWork.shared.add(.openCodeLedgerSweeps)
            let sweep = OpenCodeLedgerIngestion.sweep(databasePath: path, fromDayKey: start, throughDayKey: today,
                observedAtMs: nowMs, isCancelled: isCancelled)
            guard sweep.isCommitEligible, !isCancelled() else {
                result.failedSources.insert(source.id)
                if let signature { UnchangedSources.shared.retry(skipKey, signature, nowMs: nowMs) }
                continue
            }
            do {
                let receipt = try OpenCodeLedgerIngestion.ingest(sweep: sweep, installationID: result.installationID, store: store)
                result.committed = result.committed || receipt.committed > 0
                // Commit-eligible is not complete: partial generations may
                // omit a fact after a timeout, cap or concurrent page change.
                // Publish their evidence, but settle ONLY a complete read of
                // the exact signature, after an independently durable commit.
                if sweep.origin == .fresh, store.isAutocommitting,
                   let signature, SourceSignature.of(path) == signature {
                    UnchangedSources.shared.record(skipKey, signature)
                } else if let signature {
                    UnchangedSources.shared.retry(skipKey, signature, nowMs: nowMs)
                }
            } catch {
                result.failedSources.insert(source.id)
                if let signature { UnchangedSources.shared.retry(skipKey, signature, nowMs: nowMs) }
            }
        }
        // #177 C2: idle maintenance, only while closed days are pending
        // (first build, midnight, a new source, an epoch or settings change).
        // #233: bounded transactions for up to one second per round, so a
        // backlog of finished days is built once, within minutes, instead
        // of a few facts per round. Best effort: pending days read live.
        // (No extra `isCancelled` call: callers count its calls as checkpoints.)
        _ = try? store.maintainRollups(now: Date(timeIntervalSince1970: Double(nowMs) / 1000), forAtMost: 1)
        return result
    }
}

/// Size and modification time of a SQLite database plus its WAL. Hermes
/// writes through the WAL, so any new row changes the WAL's size or mtime.
struct SourceSignature: Equatable {
    var db: [Int64]
    var wal: [Int64]
    static func of(_ path: String) -> SourceSignature? {
        func stamp(_ p: String) -> [Int64]? {
            guard let a = try? FileManager.default.attributesOfItem(atPath: p),
                  let size = (a[.size] as? NSNumber)?.int64Value,
                  let date = a[.modificationDate] as? Date else { return nil }
            return [size, Int64(date.timeIntervalSince1970 * 1_000_000)]
        }
        guard let db = stamp(path) else { return nil }
        return SourceSignature(db: db, wal: stamp(path + "-wal") ?? [])
    }
}

/// Complete source generations and, separately, bounded retry deadlines.
/// A failed/partial read is NEVER an entry in `values`. Changed signatures
/// bypass retry backoff; unchanged transient reads use the history retry gaps.
final class UnchangedSources: @unchecked Sendable {
    static let shared = UnchangedSources()
    private struct Retry {
        var signature: SourceSignature
        var atMs: Int64
        var failures: Int
    }
    private let lock = NSLock()
    private var values: [String: SourceSignature] = [:]
    private var retries: [String: Retry] = [:]
    func defers(_ key: String, _ signature: SourceSignature, nowMs: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if values[key] == signature { return true }
        guard let retry = retries[key], retry.signature == signature else { return false }
        let elapsed = nowMs - retry.atMs
        return elapsed >= 0 && elapsed < HistoryRebuildAttempts.retryGap(retries: retry.failures - 1)
    }
    func retry(_ key: String, _ signature: SourceSignature, nowMs: Int64) {
        lock.lock(); defer { lock.unlock() }
        if retries.count >= 1024 { retries.removeAll() }
        let failures = retries[key].map { $0.signature == signature ? min($0.failures + 1, 5) : 1 } ?? 1
        retries[key] = Retry(signature: signature, atMs: nowMs, failures: failures)
        values[key] = nil
    }
    func record(_ key: String, _ signature: SourceSignature) {
        lock.lock(); defer { lock.unlock() }
        if values.count >= 1024 { values.removeAll() }
        values[key] = signature
        retries[key] = nil
    }
}
