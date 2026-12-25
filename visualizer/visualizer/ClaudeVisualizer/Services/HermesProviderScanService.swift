import Foundation
import ClaudeVisualizerCore
import Darwin

/// Read-only scanner for Hermes Agent profiles. Hermes owns these databases;
/// Visualizer only reads durable state and never opens a writable connection.
actor HermesProviderScanService {

    struct ProfileSettings: Sendable {
        let model: String?
        let provider: String?
        let effort: String?
        let fallbackActive: Bool
        let contextWindowLimit: Int?
        let maxOutputTokens: Int?
        let compressionRatio: Double?
        let codexGPTRouteAutoraise: Bool
        let compressionModelThresholds: [String: Double]
        let compressionTokenCap: Int?
        /// `providers.<p>.models.<m>.context_length`, for children's limits.
        var modelContextLengths: [String: [String: Int]] = [:]
        /// `model.base_url`, `fallback_providers` and `delegation` (s129) — an
        /// enrichment that can never invalidate the generation.
        var routing = HermesFallbackRules.RoutingConfig()
        /// The windows Hermes itself resolved (`context_length_cache.yaml`, #235).
        var resolvedContextLengths = HermesContextLengthCache.empty

        /// The route the profile's own turns are configured to run on.
        var primaryRoute: HermesFallbackRules.ConfiguredRoute? {
            guard let provider, !provider.isEmpty else { return nil }
            return .init(provider: provider, model: model, baseURL: routing.primaryBaseURL)
        }

        /// A delegated child's configured route and the fallbacks it may walk.
        /// A pinned `delegation.provider` runs children on THAT provider with
        /// no fallback chain (`delegate_tool.py`, #80450); otherwise children
        /// inherit the parent's route and chain.
        var childRouting: (primary: HermesFallbackRules.ConfiguredRoute?, chain: [HermesFallbackRules.ConfiguredRoute]) {
            if let pinned = routing.delegation {
                return (.init(provider: pinned.provider, model: pinned.model ?? model, baseURL: pinned.baseURL), [])
            }
            return (primaryRoute, routing.fallbackChain)
        }
    }

    /// Accounting remains profile-scoped even when no conversation is live.
    /// This is not a display row and is never materialized or exported.
    struct ProfileAccounting: Sendable {
        let profileName: String
        let model: String?
        /// Configured provider, kept even when no conversation is live so the
        /// Codex quota reader can still find a signed-in Codex profile.
        var provider: String? = nil
        let records: [HermesSessionRules.SessionRecord]
        let weekTurns: HermesWeeklyLedger.TurnLevel?
        let ledgerSweep: HermesLedgerSweep?
    }

    struct Generation: Sendable {
        let snapshots: [Snapshot]
        let accounting: [ProfileAccounting]
        var revision: Int = 0
    }

    struct Snapshot: Sendable {
        let row: HermesSessionRules.ProfileRow
        let profileName: String
        let settings: ProfileSettings
        let records: [HermesSessionRules.SessionRecord]
        let hasAuthoritativeUsageTelemetry: Bool
        let hasAuthoritativeOperationalStatus: Bool
        let sourceObservedAt: Date?
        let evaluatedAt: Date
        /// Plan 3: this profile's cumulative ledger observation for THIS
        /// generation. It is produced by `HermesLedgerSourceReader`'s OWN
        /// bounded, in-process, read-only sweep — never by the display query —
        /// so the ledger lane does not inherit the roster's `archived=0`,
        /// top-100 or retained-last-good behaviour. Profiles without display
        /// rows carry the same observation in `Generation.accounting`.
        let ledgerSweep: HermesLedgerSweep?
        /// This profile's real turns this week (s127), read on the fresh path
        /// only. A retained generation carries none, so the weekly ledger keeps
        /// its last level rather than folding a stale one.
        var weekTurns: HermesWeeklyLedger.TurnLevel? = nil
        /// Live background commands from this profile's `processes.json`,
        /// verified against the kernel. Fresh path only: a retained
        /// generation carries none, so no robot outlives its evidence.
        var backgroundProcesses: [HermesBackgroundProcessRules.Entry] = []

        func reappraised(
            at now: Date,
            hasAuthoritativeOperationalStatus: Bool,
            freshLedgerSweep: HermesLedgerSweep? = nil,
            freshBackgroundProcesses: [HermesBackgroundProcessRules.Entry] = []
        ) -> Snapshot {
            // A retained display read cannot attest that the live gateway
            // still owns an admission; reappraise using the transcript alone.
            let records = records.map { original in
                var record = original
                record.gatewayTurnAdmitted = false
                return record
            }
            var currentRow = row
            if currentRow.status == .working,
               let selected = records.first(where: { $0.id == row.sessionID }),
               !HermesSessionRules.isWorking(record: selected, now: now) {
                currentRow.status = .idle
            }
            return Snapshot(
                row: currentRow,
                profileName: profileName,
                settings: settings,
                records: records,
                hasAuthoritativeUsageTelemetry: hasAuthoritativeUsageTelemetry,
                hasAuthoritativeOperationalStatus: hasAuthoritativeOperationalStatus,
                sourceObservedAt: sourceObservedAt,
                evaluatedAt: now,
                // A retained DISPLAY generation is not a fresh observation, so
                // its own retained sweep keeps its label instead of advancing a
                // baseline. A separately FRESH dedicated sweep is different: it
                // really was taken now, and it is used as-is — retention of the
                // display must never relabel or suppress it.
                ledgerSweep: freshLedgerSweep ?? ledgerSweep.map {
                    $0.origin == .fresh ? $0.withOrigin(.retainedLastGood) : $0
                },
                // processes.json is read and kernel-verified on EVERY scan,
                // independent of state.db. A busy database must not hide a
                // live robot (1.5.9), and a stale one can never be carried.
                backgroundProcesses: freshBackgroundProcesses
            )
        }
    }

    private static let defaultProfileSettings = ProfileSettings(
        model: nil, provider: nil, effort: nil, fallbackActive: false,
        contextWindowLimit: nil, maxOutputTokens: nil, compressionRatio: nil,
        codexGPTRouteAutoraise: true, compressionModelThresholds: [:], compressionTokenCap: nil
    )

    private let profileDiscoveryURL: URL
    // External observation/storage owners are injectable for isolated lifecycle
    // tests. Shipping defaults retain kernel-validated process discovery.
    private let gatewayProfileReader: (@Sendable (Set<String>) -> Set<String>?)?
    private let promptSampleStorageURL: URL
    private let recordQuery: @Sendable (URL, String) -> String?
    private var lastGoodSnapshotsByProfile: [String: [Snapshot]] = [:]
    private var lastGoodAccountingByProfile: [String: ProfileAccounting] = [:]
    /// Per-profile, per-session cumulative prompt counters from the previous
    /// scan — see `fillingPromptCounterContext`.
    ///
    /// Samples that hold a reading are also persisted, so a relaunch (every
    /// install is one) does not blank a parent that is parked waiting on its
    /// children — it makes no call, so no new step, for minutes at a time.
    private lazy var promptCounterSamplesByProfile: [String: [String: HermesSessionRules.PromptCounterSample]] =
        Self.loadPersistedPromptSamples(at: promptSampleStorageURL)
    private var persistedPromptReadings: [String: [String: Int]]?
    private var promptSamplesSavedAt: Date?

    private static var promptSamplesURL: URL {
        VisualizerPaths.file("hermes-prompt-samples.json")
    }

    private static func loadPersistedPromptSamples(at url: URL) -> [String: [String: HermesSessionRules.PromptCounterSample]] {
        guard let data = try? Data(contentsOf: url), data.count <= 1_048_576,
              let decoded = try? JSONDecoder().decode(
                  [String: [String: HermesSessionRules.PromptCounterSample]].self, from: data
              ) else { return [:] }
        return decoded
    }

    /// Writes the samples that carry a reading, only when a reading changed.
    private func persistPromptSamplesIfChanged() {
        let withReadings = promptCounterSamplesByProfile.mapValues { samples in
            samples.filter { $0.value.lastCallPromptTokens != nil }
        }.filter { !$0.value.isEmpty }
        let readings = withReadings.mapValues { $0.compactMapValues(\.lastCallPromptTokens) }
        guard readings != persistedPromptReadings else { return }
        // A changed reading for a profile that is already saved waits up to a
        // minute: readings tick on every call, and rewriting the file every
        // ~17 s was needless disk wear (1.5.13). A new profile saves at once.
        let newProfile = Set(readings.keys) != Set((persistedPromptReadings ?? [:]).keys)
        if !newProfile, let at = promptSamplesSavedAt, Date().timeIntervalSince(at) >= 0,
           Date().timeIntervalSince(at) < 60 { return }
        guard let data = try? JSONEncoder().encode(withReadings) else { return }
        do {
            try SecureAtomicFileWriter.write(data, to: promptSampleStorageURL, createPrivateParent: true)
            persistedPromptReadings = readings
            promptSamplesSavedAt = Date()
        } catch {
            // Persistence is a convenience; the in-memory samples still work.
        }
    }

    private struct LedgerSweepCache: Sendable {
        let sourceGeneration: String
        let sweep: HermesLedgerSweep
    }
    private var ledgerSweepCacheByProfile: [String: LedgerSweepCache] = [:]
    private let incrementalLedgerReader = HermesIncrementalLedgerReader()
    /// Performance pass (round 4): each full scan (every 3 s) spawned
    /// `/usr/bin/sqlite3` two or three times per profile even when the
    /// profile's database had not changed — most profiles idle most of the
    /// time. The last records are reused while `state.db` and its WAL keep the
    /// same file, size and modification time (the ledger sweep's own rule).
    private var sessionRecordsByProfile: [String: (sourceGeneration: String, records: [HermesSessionRules.SessionRecord])] = [:]
    /// One session cursor per profile, shared by the record read and the
    /// weekly turn count (#150 round 5): one prepared batch per database
    /// generation, acknowledged separately by each consumer.
    private var recordCursors: [String: HermesSharedSessionCursor] = [:]
    private var recordRetries: [String: (stamp: String?, due: Date, failures: Int)] = [:]
    private var incrementalWeekTurns: [String: HermesIncrementalWeekTurns] = [:]
    private var settingsReadByURL: [URL: StampedReadCache<String, ProfileSettings>] = [:]
    private var contextLengthsReadByURL: [URL: StampedReadCache<String, HermesContextLengthCache>] = [:]
    private var processFilesByURL: [URL: StampedReadCache<String, [HermesBackgroundProcessRules.Entry]>] = [:]
    /// Parsed `gateway.lock` per file (#150 review 7): only an unchanged stamp
    /// skips the read AND the parse; the process-identity checks still run
    /// every round. An empty array is a verified absent or unparseable lock.
    private var lockFilesByURL: [URL: StampedReadCache<String, [HermesSessionRules.GatewayLock]>] = [:]
    private struct AdmissionReadKey: Equatable, Sendable {
        let database: String
        let sessionIDs: Set<String>
    }
    private typealias Admissions = Set<HermesGatewayAdmissions.Candidate>
    private struct AdmissionState {
        let candidates: Admissions
        let owned: Admissions
    }
    private var admissionReads: [String: StampedReadCache<AdmissionReadKey, Admissions>] = [:]
    private struct CachedGeneration {
        let key: [String]
        let background: [HermesBackgroundProcessRules.Entry]
        let admissions: [String: AdmissionState]
        let evaluatedAt: Date
        let nextClockChange: Date
        let generation: Generation
    }
    private var generationCache: CachedGeneration?
    private(set) var workCounts = WorkCounts()
    struct WorkCounts: Equatable, Sendable {
        var generations = 0
        var configParses = 0
        var processFileReads = 0
        var recordReads = 0
        var metadataRows = 0
        var detailRows = 0
        var lockParses = 0
    }
    private var gatewayObservations: [Int: (identity: ProcessIdentity, observation: HermesSessionRules.GatewayProcessObservation, executable: String, stamps: [String?])] = [:]
    private var lastGoodRunningProfiles: Set<String>?
    private var lastGoodRunningProfilesObservedAt: Date?
    /// #127: the shared gateway's routing index (root `state.db`) was read by a
    /// `/usr/bin/sqlite3` child on EVERY three-second scan, changed or not. It
    /// is now re-read only when that database's stamp moves (the same rule as
    /// `sessionRecordsByProfile`), and so is each profile's legacy routing table.
    private var sharedRoutingRead = StampedReadCache<String, [String: Set<String>]>()
    private var legacyRoutingReadByProfile: [String: StampedReadCache<String, Set<String>>] = [:]

    init(profileDiscoveryURL: URL = SourceRegistry.current.primary(.hermes).root.appendingPathComponent("profiles", isDirectory: true),
         gatewayProfileReader: (@Sendable (Set<String>) -> Set<String>?)? = nil,
         promptSampleStorageURL: URL? = nil,
         recordQuery: @escaping @Sendable (URL, String) -> String? = { ReadOnlySQLiteQuery.query(databaseURL: $0, sql: $1) }) {
        self.recordQuery = recordQuery
        self.profileDiscoveryURL = profileDiscoveryURL
        self.gatewayProfileReader = gatewayProfileReader
        self.promptSampleStorageURL = promptSampleStorageURL ?? Self.promptSamplesURL
    }

    func scan(now: Date = Date()) async -> [Snapshot] {
        guard !Task.isCancelled else { return [] }
        return scanSync(now: now, processTable: KernelProcessTable.snapshot()).snapshots
    }

    func scanGeneration(now: Date = Date(), processTable: [ProcessTableEntry]? = KernelProcessTable.snapshot()) async -> Generation {
        guard !Task.isCancelled else { return Generation(snapshots: [], accounting: []) }
        return scanSync(now: now, processTable: processTable)
    }

    private func scanSync(now: Date, processTable: [ProcessTableEntry]?) -> Generation {
        let discovery = profileDescriptors()
        let descriptors = discovery.descriptors
        let discoveredNames = Set(descriptors.map(\.name))

        let runningProfiles: Set<String>
        let runningProfilesAreAuthoritative: Bool
        // 1.5.2: the shared fleet launcher runs one gateway for many profiles
        // with no `--profile` on its command line, so command-line discovery
        // alone found no gateway at all: every routed chat read as offline
        // (grey) and the roster lost its running-gateway admission. Each
        // served profile's own gateway.lock names the live process.
        let liveLocks = lockedGatewayProfiles(descriptors)
        let lockedProfiles = Set(liveLocks.keys)
        if let detected = runningGatewayProfiles(knownProfiles: discoveredNames, processTable: processTable).map({ $0.union(lockedProfiles) }) {
            lastGoodRunningProfiles = detected
            lastGoodRunningProfilesObservedAt = now
            runningProfiles = detected
            runningProfilesAreAuthoritative = true
        } else if !lockedProfiles.isEmpty {
            // A verified lock is direct evidence even when an unrelated
            // process made the command-line enumeration unverifiable.
            runningProfiles = lockedProfiles.union(lastGoodRunningProfiles ?? [])
            runningProfilesAreAuthoritative = true
        } else {
            runningProfiles = lastGoodRunningProfiles ?? []
            runningProfilesAreAuthoritative = Self.isRetainedSourceFresh(
                observedAt: lastGoodRunningProfilesObservedAt,
                now: now
            )
        }

        // Gateway/DB recency admits only live rows, never accounting.
        // Only a live conversation can earn a display row below.
        let roster = Set(HermesSessionRules.rosterProfileNames(
            discovered: descriptors.map {
                HermesSessionRules.DiscoveredProfile(
                    name: $0.name,
                    stateDatabaseModifiedAt: stateDatabaseModifiedAt(for: $0.url)
                )
            },
            runningProfiles: runningProfiles,
            now: now
        ))
        // Retention may only be trimmed by an AUTHORITATIVE discovery pass — a
        // fallback roster from an unreadable profiles directory must not evict
        // real profiles' retained generations.
        if discovery.isAuthoritative {
            lastGoodSnapshotsByProfile = lastGoodSnapshotsByProfile.filter { discoveredNames.contains($0.key) }
            lastGoodAccountingByProfile = lastGoodAccountingByProfile.filter { discoveredNames.contains($0.key) }
            ledgerSweepCacheByProfile = ledgerSweepCacheByProfile.filter { discoveredNames.contains($0.key) }
            sessionRecordsByProfile = sessionRecordsByProfile.filter { discoveredNames.contains($0.key) }
            admissionReads = admissionReads.filter { discoveredNames.contains($0.key) }
            recordCursors = recordCursors.filter { discoveredNames.contains($0.key) }
            recordRetries = recordRetries.filter { discoveredNames.contains($0.key) }
            incrementalWeekTurns = incrementalWeekTurns.filter { discoveredNames.contains($0.key) }
            promptCounterSamplesByProfile = promptCounterSamplesByProfile.filter { discoveredNames.contains($0.key) }
            legacyRoutingReadByProfile = legacyRoutingReadByProfile.filter { discoveredNames.contains($0.key) }
        }

        var snapshots: [Snapshot] = []
        var accounting: [ProfileAccounting] = []
        var allSourcesFresh = true

        // Live background commands (robots). The shared gateway may write the
        // same entry into several profiles' files; merge, then keep only
        // processes the kernel confirms are still the ones Hermes started.
        let hermesRoot = profileDiscoveryURL.deletingLastPathComponent()
        let processFiles = ([hermesRoot] + descriptors.map(\.url)).compactMap { url in
            let file = url.appendingPathComponent("processes.json")
            var cache = processFilesByURL[file] ?? StampedReadCache()
            defer { processFilesByURL[file] = cache }
            let entries = cache.value(stamp: { ScanInputStamp.file(file) }, read: {
                if ScanInputStamp.file(file) == "missing" { return [] }
                workCounts.processFileReads += 1
                return (try? Data(contentsOf: file)).flatMap(HermesBackgroundProcessRules.decode)
            })
            if entries == nil { allSourcesFresh = false }
            return entries
        }
        let liveBackground = HermesBackgroundProcessRules.merged(processFiles).filter { entry in
            let identity = processIdentity(for: entry.pid)
            let live = identity.map { Int64($0.startedSeconds) * 100 + Int64($0.startedMicroseconds) / 10_000 }
            return HermesBackgroundProcessRules.isSameProcess(entry: entry, liveStartCentiseconds: live)
        }

        // #150: prove every input and every clock predicate unchanged BEFORE
        // routing, lineage, weekly aggregation, materialization and publication.
        let sourceKey = inputFiles(descriptors)
        let key = sourceKey.map { $0 + runningProfiles.sorted() + ["live-locks"] + lockedProfiles.sorted()
            + ["roster"] + roster.sorted() + [String(runningProfilesAreAuthoritative)] }
        var gatewayProbe: HermesGatewayOwner.Probe?
        func identify(_ lock: LiveGatewayLock, profileURL: URL) -> HermesGatewayOwner? {
            if gatewayProbe == nil { gatewayProbe = HermesGatewayOwner.Probe(root: hermesRoot) }
            return gatewayProbe?.owner(of: lock.value, profileHome: profileURL)
        }
        func admissionsUnchanged(_ cached: [String: AdmissionState]) -> Bool {
            // The file key covers the SQL candidates, but a gateway can stop
            // serving a profile with no DB or lock write. Refresh only that
            // live proof, not the derived generation or the SQL reads.
            guard !cached.isEmpty else { return true }
            for descriptor in descriptors {
                guard let state = cached[descriptor.name] else { continue }
                guard let lock = liveLocks[descriptor.name] else { return false }
                let owner = identify(lock, profileURL: descriptor.url)
                let owned = HermesGatewayAdmissions.owned(state.candidates, by: owner, profileHome: descriptor.url)
                guard owned == state.owned,
                      ScanInputStamp.file(descriptor.url.appendingPathComponent("gateway.lock")) == lock.stamp else { return false }
            }
            // Do not return cached rows if identify overlapped a source write.
            return inputFiles(descriptors) == sourceKey
        }
        var admissions: [String: AdmissionState] = [:]
        guard !Task.isCancelled else { return Generation(snapshots: [], accounting: []) }
        if discovery.isAuthoritative, runningProfilesAreAuthoritative, allSourcesFresh,
           let key, let cached = generationCache, cached.key == key,
           cached.background == liveBackground,
           // Date arithmetic and SQLite millisecond leases can straddle an
           // inclusive boundary. Recompute there; never retain a stale status.
           now >= cached.evaluatedAt, now < cached.nextClockChange.addingTimeInterval(-0.001),
           admissionsUnchanged(cached.admissions), !Task.isCancelled {
            let snapshots = cached.generation.snapshots.map { snapshot in
                Snapshot(row: snapshot.row, profileName: snapshot.profileName,
                         settings: snapshot.settings, records: snapshot.records,
                         hasAuthoritativeUsageTelemetry: snapshot.hasAuthoritativeUsageTelemetry,
                         hasAuthoritativeOperationalStatus: snapshot.hasAuthoritativeOperationalStatus,
                         sourceObservedAt: now, evaluatedAt: now,
                         ledgerSweep: snapshot.ledgerSweep?.withOrigin(.retainedLastGood),
                         weekTurns: snapshot.weekTurns, backgroundProcesses: snapshot.backgroundProcesses)
            }
            let accounting = cached.generation.accounting.map { profile in
                ProfileAccounting(profileName: profile.profileName, model: profile.model, provider: profile.provider,
                                  records: profile.records, weekTurns: profile.weekTurns,
                                  ledgerSweep: profile.ledgerSweep?.withOrigin(.retainedLastGood))
            }
            // Metadata has re-verified this generation now. A later read failure
            // must retain from this observation, not the original cache fill.
            for descriptor in descriptors {
                lastGoodSnapshotsByProfile[descriptor.name] = snapshots.filter { $0.profileName == descriptor.name }
            }
            for profile in accounting { lastGoodAccountingByProfile[profile.profileName] = profile }
            return Generation(snapshots: snapshots, accounting: accounting, revision: cached.generation.revision)
        }
        workCounts.generations += 1

        // The shared gateway's live routing index (root state.db), read once.
        let sharedRoutingURL = profileDiscoveryURL.deletingLastPathComponent().appendingPathComponent("state.db")
        // Nil when absent or unreadable: then each profile's legacy table is used.
        let sharedRouted: [String: Set<String>]? = FileManager.default.fileExists(atPath: sharedRoutingURL.path)
            ? sharedRoutingRead.value(
                stamp: { Self.ledgerSourceGeneration(databaseURL: sharedRoutingURL) },
                read: {
                    SQLiteBridge.query(databaseURL: sharedRoutingURL, sql: HermesSessionRules.sharedRoutedSessionsQuery)
                        .flatMap { HermesSessionRules.sharedRoutedSessionIDs(fromSQLiteJSON: Data($0.utf8)) }
                })
            : nil
        if ScanInputStamp.file(sharedRoutingURL) != "missing", sharedRouted == nil { allSourcesFresh = false }

        for descriptor in descriptors.sorted(by: { $0.name < $1.name }) {
            guard !Task.isCancelled else { return Generation(snapshots: snapshots, accounting: accounting) }
            let profileName = descriptor.name
            let profileURL = descriptor.url

            // Plan 3's dedicated ledger sweep is its OWN lane: it is read FIRST,
            // for every discovered profile whose state database can be opened,
            // BEFORE any configuration or display decision. A config parse
            // failure, a display query failure or a retained display generation
            // therefore cannot suppress an otherwise readable two-table sweep —
            // and a retained generation cannot relabel or suppress a sweep that
            // really was taken now.
            // #150 round 6: the ledger cursor, the session cursor and the
            // record read share ONE read-only connection to this profile's
            // database (they used to open about twenty, each parsing the whole
            // schema again). Same reads, same order, same fallbacks. If the
            // handle cannot prove it still reads the file this path names
            // (#199), the step's results are dropped and the step runs again
            // per query.
            let profileReads = ReadOnlySQLiteQuery.withConnection(
                databaseURL: profileURL.appendingPathComponent("state.db")
            ) { _ in
                let freshLedgerSweep = readLedgerSweep(
                    profileURL: profileURL,
                    profileName: profileName,
                    now: now
                )

                let freshSettings = configuredProfileSettings(at: profileURL.appendingPathComponent("config.yaml"))
                let freshRecords = readSessionRecords(
                    databaseURL: profileURL.appendingPathComponent("state.db"),
                    fallbackProfileName: profileName, now: now
                )
                let candidates: AdmissionRead?
                if let freshRecords, liveLocks[profileName] != nil, roster.contains(profileName) {
                    candidates = readGatewayAdmissions(freshRecords, profileName: profileName, profileURL: profileURL)
                } else {
                    candidates = AdmissionRead(source: nil, candidates: [])
                }
                return (freshLedgerSweep, freshSettings, freshRecords, candidates)
            }
            let (freshLedgerSweep, freshSettings, freshRecords, candidates) = profileReads
            if freshSettings == nil || freshRecords == nil || candidates == nil { allSourcesFresh = false }

            // Configuration and SQLite telemetry are one publication generation.
            // Once a complete generation has been observed, failure of EITHER
            // source returns those exact already-derived Snapshots — settings,
            // records, rows, and observation time — without mixing old config
            // with new database rows (or vice versa).
            if (freshSettings == nil || freshRecords == nil),
               let retained = lastGoodSnapshotsByProfile[profileName] {
                let sourceIsFresh = Self.isRetainedSourceFresh(
                    observedAt: retained.first?.sourceObservedAt,
                    now: now
                )
                let retainedAccounting = lastGoodAccountingByProfile[profileName]
                accounting.append(ProfileAccounting(
                    profileName: profileName, model: retainedAccounting?.model,
                    provider: retainedAccounting?.provider,
                    records: retainedAccounting?.records ?? [], weekTurns: nil,
                    ledgerSweep: freshLedgerSweep ?? retainedAccounting?.ledgerSweep.map {
                        $0.origin == .fresh ? $0.withOrigin(.retainedLastGood) : $0
                    }))
                snapshots.append(contentsOf: retained.filter { _ in roster.contains(profileName) }.map { snapshot in
                    snapshot.reappraised(
                        at: now,
                        hasAuthoritativeOperationalStatus: sourceIsFresh
                            && runningProfilesAreAuthoritative
                            && snapshot.row.status != .unknown,
                        freshLedgerSweep: freshLedgerSweep,
                        freshBackgroundProcesses: liveBackground
                    )
                })
                continue
            }

            // Only a complete read (first-hand, or this database's own cached
            // complete read) is cache-complete: timed-out, partial, schema-drift
            // and cancelled sweeps keep their origin and retry next round.
            if let sweep = freshLedgerSweep {
                if sweep.origin != .fresh, sweep.origin != .retainedLastGood { allSourcesFresh = false }
            } else {
                allSourcesFresh = false
            }
            var settings = freshSettings ?? Self.defaultProfileSettings
            settings.resolvedContextLengths = resolvedContextLengths(profileURL: profileURL)

            // Without a readable conversation there is no live row to publish.
            guard var records = freshRecords else {
                accounting.append(ProfileAccounting(profileName: profileName, model: settings.model,
                    provider: settings.provider,
                    records: [], weekTurns: nil, ledgerSweep: freshLedgerSweep))
                continue
            }

            if let candidates, !candidates.candidates.isEmpty, let source = candidates.source,
               let lock = liveLocks[profileName] {
                let owner = identify(lock, profileURL: profileURL)
                // Keep the candidates even without an owner so a later poll
                // can detect the gateway starting to serve this profile again.
                let current = owner == nil ? candidates.candidates : source.revalidate(candidates.candidates) {
                    let databaseURL = profileURL.appendingPathComponent("state.db")
                    return ReadOnlySQLiteQuery.withConnection(databaseURL: databaseURL) { _ in
                        queryGatewayAdmissions(records, databaseURL: databaseURL)
                    }
                }
                if ScanInputStamp.file(profileURL.appendingPathComponent("gateway.lock")) == lock.stamp {
                    let owned = HermesGatewayAdmissions.owned(current, by: owner, profileHome: profileURL)
                    if !current.isEmpty { admissions[profileName] = AdmissionState(candidates: current, owned: owned) }
                    records = HermesGatewayAdmissions.filling(records, owned: owned)
                } else {
                    allSourcesFresh = false
                }
            }

            // `effectiveRoutedSessionIDs` turns a failed legacy read into [];
            // remember the failure here so it is never mistaken for a complete
            // (empty) source and is retried next round.
            var legacyRoutingFailed = false
            let routedSessionIDs = HermesSessionRules.effectiveRoutedSessionIDs(
                profileName: profileName,
                shared: sharedRouted,
                legacy: {
                    let databaseURL = profileURL.appendingPathComponent("state.db")
                    var cache = legacyRoutingReadByProfile[profileName] ?? StampedReadCache()
                    defer { legacyRoutingReadByProfile[profileName] = cache }
                    let legacy = cache.value(
                        stamp: { Self.ledgerSourceGeneration(databaseURL: databaseURL) },
                        read: {
                            SQLiteBridge.query(
                                databaseURL: databaseURL,
                                sql: HermesSessionRules.routedSessionIDsQuery
                            ).flatMap { HermesSessionRules.routedSessionIDs(fromSQLiteJSON: Data($0.utf8)) }
                        })
                    if legacy == nil { legacyRoutingFailed = true }
                    return legacy
                })
            if legacyRoutingFailed { allSourcesFresh = false }
            let rows = HermesSessionRules.profileRows(
                profileName: profileName,
                gatewayRunning: runningProfiles.contains(profileName),
                sessions: records,
                now: now,
                trackedProfiles: roster,
                routedSessionIDs: routedSessionIDs
            )

            let weekTurns = weekTurnLevel(
                profileName: profileName,
                databaseURL: profileURL.appendingPathComponent("state.db"),
                now: now
            )
            if weekTurns == nil { allSourcesFresh = false }
            let profileAccounting = ProfileAccounting(profileName: profileName, model: rows.first?.model ?? settings.model,
                provider: settings.provider,
                records: records, weekTurns: weekTurns, ledgerSweep: freshLedgerSweep)
            accounting.append(profileAccounting)
            let freshSnapshots = rows.map { row in
                Snapshot(
                    row: row,
                    profileName: profileName,
                    settings: settings,
                    records: records,
                    hasAuthoritativeUsageTelemetry: true,
                    hasAuthoritativeOperationalStatus: runningProfilesAreAuthoritative
                        && row.status != .unknown,
                    sourceObservedAt: now,
                    evaluatedAt: now,
                    ledgerSweep: freshLedgerSweep,
                    weekTurns: weekTurns,
                    backgroundProcesses: liveBackground
                )
            }
            // A last-good generation must be complete. Initial readable session
            // telemetry may still be shown with unknown/default configuration,
            // but it is not eligible to replace the atomic retention cache.
            if freshSettings != nil {
                lastGoodSnapshotsByProfile[profileName] = freshSnapshots
                lastGoodAccountingByProfile[profileName] = profileAccounting
            }
            snapshots.append(contentsOf: freshSnapshots)
        }

        let result = Generation(snapshots: snapshots, accounting: accounting, revision: workCounts.generations)
        // A raced write, failed source or retained error is never acknowledged.
        if discovery.isAuthoritative, runningProfilesAreAuthoritative, allSourcesFresh,
           let sourceKey, let key, inputFiles(descriptors) == sourceKey,
           descriptors.allSatisfy({ descriptor in
               settingsReadByURL[descriptor.url.appendingPathComponent("config.yaml")] != nil
                   && sessionRecordsByProfile[descriptor.name] != nil
           }),
           snapshots.allSatisfy({ $0.sourceObservedAt == now }) {
            generationCache = CachedGeneration(key: key, background: liveBackground, admissions: admissions,
                evaluatedAt: now, nextClockChange: nextClockChange(after: now), generation: result)
        } else {
            generationCache = nil
        }
        return result
    }

    private func inputFiles(_ descriptors: [(name: String, url: URL)]) -> [String]? {
        let root = profileDiscoveryURL.deletingLastPathComponent()
        let files = [root.appendingPathComponent("state.db"), root.appendingPathComponent("state.db-wal"),
                     root.appendingPathComponent("processes.json")] + descriptors.flatMap { descriptor in
            ["config.yaml", "state.db", "state.db-wal", "processes.json", "gateway.lock",
             HermesContextLengthCache.fileName].map {
                descriptor.url.appendingPathComponent($0)
            }
        }
        var result: [String] = []
        for file in files {
            guard let stamp = ScanInputStamp.file(file) else { return nil }
            result += [file.path, stamp]
        }
        return result
    }

    /// Plan clock invalidation only when a generation changes, not by walking
    /// every historical record on each poll. Include both sides of every
    /// profileRows/isWorking inequality; backwards clocks invalidate separately.
    private func nextClockChange(after now: Date) -> Date {
        let weekStart = WeeklyCalendar.mondayWeekStart(containing: now)
        var next = WeeklyCalendar.mondayWeekStart(containing: weekStart.addingTimeInterval(8 * 86_400))
        func consider(_ date: Date, inclusiveUpperBound: Bool = false) {
            let boundary = inclusiveUpperBound
                ? Date(timeIntervalSince1970: date.timeIntervalSince1970.nextUp) : date
            if boundary > now, boundary < next { next = boundary }
        }
        // Independent readers can recover on different scans. Every debt must
        // escape the outer gate; an overdue deadline means do not cache now.
        func reconcile(_ due: Date?) {
            if let due { next = min(next, max(now, due)) }
        }
        for cursor in recordCursors.values { reconcile(cursor.reconcileDeadline) }
        for reader in incrementalWeekTurns.values { reconcile(reader.reconcileDeadline) }
        for profile in ledgerSweepCacheByProfile.keys {
            reconcile(incrementalLedgerReader.reconcileDeadline(scope: profile))
        }
        for cached in sessionRecordsByProfile.values {
            for record in cached.records {
                let activity = record.lastActivityAt ?? record.startedAt
                consider(activity.addingTimeInterval(-5))
                for window in [HermesSessionRules.defaultActiveWindow,
                               HermesSessionRules.liveSessionActivityWindow,
                               HermesSessionRules.kanbanIdleGraceWindow] {
                    consider(activity.addingTimeInterval(window), inclusiveUpperBound: true)
                }
                if let ended = record.endedAt {
                    consider(ended.addingTimeInterval(-5))
                    consider(ended.addingTimeInterval(HermesSessionRules.endedSessionGraceWindow), inclusiveUpperBound: true)
                }
                if let acquired = record.turnLeaseAcquiredAt { consider(acquired.addingTimeInterval(-5)) }
                if let expires = record.turnLeaseExpiresAt { consider(expires) }
            }
        }
        return next
    }

    /// The self-hosted names materialization reads for route labels. It is a
    /// materialization INPUT (#150 review 5): a settled scan revision may skip
    /// materializing only while this is unchanged.
    nonisolated static func materializationSelfHostedNames(defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: SelfHostedNameRules.defaultsKey) as? [String: String] ?? [:]
    }

    @MainActor
    static func materialize(
        _ snapshots: [Snapshot],
        weeklyByProfile: [String: HermesWeeklyLedger.ProfileWeek] = [:],
        machineID: String = "local"
    ) -> [ClaudeSession] {
        let counts = Dictionary(grouping: snapshots, by: \.profileName).mapValues(\.count)
        let materialized = snapshots.compactMap { snapshot in
            makeSession(
                from: snapshot.row,
                profileName: snapshot.profileName,
                settings: snapshot.settings,
                records: snapshot.records,
                hasAuthoritativeUsageTelemetry: snapshot.hasAuthoritativeUsageTelemetry,
                hasAuthoritativeOperationalStatus: snapshot.hasAuthoritativeOperationalStatus,
                sourceObservedAt: snapshot.sourceObservedAt,
                weekly: counts[snapshot.profileName] == 1 ? weeklyByProfile[snapshot.profileName] : nil,
                machineID: machineID,
                multipleConversations: (counts[snapshot.profileName] ?? 0) > 1,
                now: snapshot.evaluatedAt,
                backgroundProcesses: snapshot.backgroundProcesses
            )
        }

        return HermesProfilePresentation.ordered(materialized)
    }

    /// This profile's real turns in the current calendar week, throttled.
    private func weekTurnLevel(
        profileName: String,
        databaseURL: URL,
        now: Date
    ) -> HermesWeeklyLedger.TurnLevel? {
        let weekStart = WeeklyCalendar.mondayWeekStart(containing: now)
        var reader = incrementalWeekTurns[profileName] ?? HermesIncrementalWeekTurns(cursor: sessionCursor(profileName))
        defer { incrementalWeekTurns[profileName] = reader }
        let weekEnd = WeeklyCalendar.mondayWeekStart(containing: weekStart.addingTimeInterval(8 * 86_400))
        // One read-only connection for the weekly view and its count (#150 round 6).
        guard let count = ReadOnlySQLiteQuery.withConnection(databaseURL: databaseURL, { _ in
            reader.read(databaseURL: databaseURL, weekStart: weekStart, weekEnd: weekEnd, now: now)
        }) else { return nil }
        return HermesWeeklyLedger.TurnLevel(
            profileName: profileName,
            profileDisplayName: Self.displayProfileName(profileName),
            weekStart: weekStart,
            count: count
        )
    }

    /// Real turns in one profile database over `[weekStart, weekEnd)`, or nil
    /// when the database cannot be read.
    nonisolated static func weekTurnCount(databaseURL: URL, weekStart: Date, weekEnd: Date) -> Int? {
        guard FileManager.default.fileExists(atPath: databaseURL.path),
              let output = SQLiteBridge.query(
                databaseURL: databaseURL,
                sql: HermesSessionRules.weekTurnCandidatesQuery(weekStart: weekStart, weekEnd: weekEnd)
              ) else { return nil }
        return HermesSessionRules.weekTurnCount(fromSQLiteJSON: Data(output.utf8))
    }

    /// Real turns per profile for an ARCHIVED week, for the weekly browser.
    /// Weeks archived before s127 carry `turnCount: 0` for every Hermes row;
    /// the databases still hold those messages, so the count is re-read.
    nonisolated static func archivedWeekTurnCounts(
        profileNames: [String],
        weekStart: Date,
        weekEnd: Date,
        registry: SourceRegistry = .current
    ) -> [String: Int] {
        let hermesRoot = registry.primary(.hermes).root
        var counts: [String: Int] = [:]
        for name in Set(profileNames) {
            let profileURL = name == "default"
                ? hermesRoot
                : hermesRoot.appendingPathComponent("profiles/\(name)", isDirectory: true)
            if let count = weekTurnCount(
                databaseURL: profileURL.appendingPathComponent("state.db"),
                weekStart: weekStart,
                weekEnd: weekEnd
            ) {
                counts[name] = count
            }
        }
        return counts
    }

    /// One scan's inputs for the Hermes weekly ledger: EVERY db session row
    /// (roots and delegated children, uncapped — the display cap must not
    /// shrink weekly accounting) as a `RecordObservation`, plus the profiles
    /// with active work right now for the active-time sampler. Accounting is
    /// independent of display rows; snapshots supply only active-time evidence.
    /// The ledger needs db session ids that `ClaudeSession` does not carry.
    nonisolated static func weeklyLedgerInputs(
        _ snapshots: [Snapshot], accounting: [ProfileAccounting]? = nil
    ) -> (
        observations: [HermesWeeklyLedger.RecordObservation],
        activeProfiles: Set<String>,
        turnLevels: [HermesWeeklyLedger.TurnLevel]
    ) {
        var observations: [HermesWeeklyLedger.RecordObservation] = []
        var activeProfiles: Set<String> = []
        var turnLevels: [HermesWeeklyLedger.TurnLevel] = []
        var seenProfiles = Set<String>()
        let profiles = accounting ?? snapshots.map {
            ProfileAccounting(profileName: $0.profileName, model: $0.row.model ?? $0.settings.model,
                provider: $0.settings.provider,
                records: $0.records, weekTurns: $0.weekTurns, ledgerSweep: $0.ledgerSweep)
        }
        for snapshot in profiles {
            if seenProfiles.insert(snapshot.profileName).inserted {
                let displayName = displayProfileName(snapshot.profileName)
                if let weekTurns = snapshot.weekTurns { turnLevels.append(weekTurns) }
                let fallbackModel = snapshot.model
                for record in snapshot.records {
                    observations.append(HermesWeeklyLedger.RecordObservation(
                        profileName: snapshot.profileName,
                        profileDisplayName: displayName,
                        sessionID: record.id,
                        model: record.model ?? fallbackModel,
                        startedAt: record.startedAt,
                        isDelegation: record.countsAsDelegation,
                        counters: HermesWeeklyLedger.Counters(
                            inputTokens: record.inputTokens ?? 0,
                            outputTokens: record.outputTokens ?? 0,
                            cacheReadTokens: record.cacheReadTokens ?? 0,
                            cacheWriteTokens: record.cacheWriteTokens ?? 0,
                            toolCalls: record.toolCallCount ?? 0,
                            apiCalls: record.apiCallCount ?? 0,
                            compactions: record.compactionCount,
                            toolCounts: record.toolCounts
                        )
                    ))
                }
            }
        }
        for snapshot in snapshots {
            // Active time is sampled once per profile, but ANY independent
            // root (not just the first row) may make that profile active.
            guard snapshot.hasAuthoritativeOperationalStatus else { continue }
            let rowActive = snapshot.row.status == .working
            let childActive = snapshot.row.sessionID.map { selectedSessionID in
                HermesSessionRules.subagentDescendants(
                    selectedSessionID: selectedSessionID,
                    sessions: snapshot.records
                ).contains { record in
                    HermesSessionRules.isWorking(record: record, now: snapshot.evaluatedAt)
                }
            } ?? false
            if rowActive || childActive {
                activeProfiles.insert(snapshot.profileName)
            }
        }
        return (observations, activeProfiles, turnLevels)
    }

    @MainActor
    private static func makeSession(
        from row: HermesSessionRules.ProfileRow,
        profileName: String,
        settings: ProfileSettings,
        records: [HermesSessionRules.SessionRecord],
        hasAuthoritativeUsageTelemetry: Bool,
        hasAuthoritativeOperationalStatus: Bool,
        sourceObservedAt: Date?,
        weekly: HermesWeeklyLedger.ProfileWeek?,
        machineID: String,
        multipleConversations: Bool,
        now: Date,
        backgroundProcesses: [HermesBackgroundProcessRules.Entry] = []
    ) -> ClaudeSession? {
        guard row.sessionID != nil else { return nil }
        let selected = records.first { $0.id == row.sessionID }
        let scoped = row.sessionID.map { HermesSessionRules.conversationRecords(selectedSessionID: $0, sessions: records) } ?? []
        func sum(_ value: (HermesSessionRules.SessionRecord) -> Int) -> Int? {
            var total = 0
            for record in scoped {
                let next = total.addingReportingOverflow(value(record))
                guard !next.overflow else { return nil }
                total = next.partialValue
            }
            return total
        }
        guard let input = sum({ $0.inputTokens ?? 0 }), let output = sum({ $0.outputTokens ?? 0 }),
              let cacheRead = sum({ $0.cacheReadTokens ?? 0 }), let cacheWrite = sum({ $0.cacheWriteTokens ?? 0 }),
              let calls = sum({ $0.apiCallCount ?? 0 }),
              let tools = sum({ $0.toolCallCount ?? $0.toolCounts.values.reduce(0, +) }),
              let compactions = sum({ $0.compactionCount ?? 0 }) else { return nil }
        var toolCounts: [String: Int] = [:]
        for record in scoped {
            for (name, count) in record.toolCounts {
                let next = (toolCounts[name] ?? 0).addingReportingOverflow(count)
                guard !next.overflow else { return nil }
                toolCounts[name] = next.partialValue
            }
        }
        // The route that answered the latest call (s129). `sessions`' billing
        // columns keep the FIRST accounted route, so after a mid-session
        // fallback they still name the primary.
        let served = selected?.servedRoute
        let selfHostedNames = Self.materializationSelfHostedNames()
        let routing = HermesFallbackRules.verdict(
            served: served,
            gatewayRuntime: selected?.gatewayRuntime,
            primary: settings.primaryRoute,
            chain: settings.routing.fallbackChain,
            selfHostedNames: selfHostedNames
        )
        let onFallback = routing?.onFallback == true
        let model = served?.model ?? row.model ?? settings.model
        let provider = served?.provider ?? row.billingProvider ?? settings.provider
        let effort = row.effort ?? settings.effort
        // On a fallback the profile's `model.context_length` describes the
        // primary model (Hermes itself clears it when it switches), so the
        // window is resolved for the model that is actually answering.
        // The rule is shared with the Linux collector (#143).
        let contextLimit = HermesSessionRules.sessionContextWindowLimit(
            model: model,
            provider: provider,
            baseURL: served?.baseURL ?? row.billingBaseURL ?? settings.routing.primaryBaseURL,
            onFallback: onFallback,
            declared: settings.modelContextLengths,
            profileModel: settings.model,
            profileContextLimit: settings.contextWindowLimit,
            resolved: settings.resolvedContextLengths
        )
        let compressionThreshold = HermesSessionRules.effectiveCompressionThreshold(
            model: model,
            provider: provider,
            allowCodexGPTRouteAutoraise: settings.codexGPTRouteAutoraise,
            contextWindowLimit: contextLimit,
            maxOutputTokens: row.maxOutputTokens ?? settings.maxOutputTokens,
            configuredRatio: settings.compressionRatio,
            modelThresholds: settings.compressionModelThresholds,
            absoluteCap: settings.compressionTokenCap
        )

        let isWorking = hasAuthoritativeOperationalStatus && row.status == .working
        let isAlive = hasAuthoritativeOperationalStatus
            && (row.status == .working || row.status == .idle)
        let profileDisplayName = displayProfileName(profileName)
        let stableID = row.sessionID.map {
            HermesConversationRules.presentationID(machineID: machineID, profileName: profileName,
                rootID: row.logicalRootID, segmentID: $0)
        } ?? "hermes-\(profileName)"
        let conversation = HermesConversationMetadata.make(
            machineID: machineID, profileName: profileName, profileLabel: profileDisplayName,
            kind: .conversation,
            ordinal: row.displayOrdinal, title: row.sessionID == nil ? nil : row.title)
        let displayName = row.displayName
        let authoritativeTimelineDate = HermesSessionRules.authoritativeTimelineDate(for: row)
        let startedAt = row.startedAt ?? Date(timeIntervalSince1970: 0)
        let lastEntryDate = row.lastActivityAt ?? row.endedAt ?? row.startedAt ?? startedAt
        let subagents = childSubagents(
            parentSessionID: row.sessionID,
            records: records,
            allowActive: hasAuthoritativeOperationalStatus,
            settings: settings,
            selfHostedNames: selfHostedNames,
            now: now
        )
        let currentTaskStart = HermesSessionRules.activeWorkStart(
            mainWorking: isWorking,
            mainTurnStartedAt: selected?.turnStartedAt,
            activeChildStarts: subagents.filter(\.isActive).compactMap(\.startDate)
        )
        let activeTool = hasAuthoritativeOperationalStatus
            ? activeToolName(from: selected?.activityDescription) : nil

        let usage: TokenUsage?
        let showsLiveContext = HermesRosterRules.carriesLiveContext(isWorking: isWorking, endedAt: row.endedAt)
        if let used = row.contextWindowUsed, used > 0, let model, !model.isEmpty, showsLiveContext {
            usage = TokenUsage(
                inputTokens: 0,
                cacheCreationInputTokens: 0,
                cacheReadInputTokens: 0,
                outputTokens: 0,
                model: model,
                effort: effort,
                contextWindowUsedOverride: used,
                contextWindowLimitOverride: contextLimit,
                requiresKnownContextWindow: true
            )
        } else {
            usage = nil
        }

        guard let totalTokens = HermesSessionRules.canonicalTokenTotal(
            input: input,
            outputIncludingReasoning: output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite
        ) else { return nil }
        var session = ClaudeSession(
            id: stableID,
            pid: 0,
            cwd: profileName == "default" ? "~/.hermes" : "~/.hermes/profiles/\(profileName)",
            startedAt: startedAt,
            provider: .hermes,
            displayNameOverride: displayName,
            usage: usage,
            activeTime: 0,
            currentTaskStart: currentTaskStart,
            currentTaskIsActive: isWorking,
            hasPendingToolCall: activeTool != nil,
            activeTools: activeTool.map { [$0] } ?? [],
            totalTokensConsumed: totalTokens,
            estimatedCostUSD: row.estimatedCostUSD,
            weeklyTokensConsumed: weekly?.tokens ?? 0,
            weeklyActiveTime: weekly?.activeSeconds ?? 0,
            weeklyCostUSD: weekly?.estimatedCostUSD ?? 0,
            weeklyCacheCreation: weekly?.cacheWriteTokens ?? 0,
            weeklyCacheRead: weekly?.cacheReadTokens ?? 0,
            weeklyInputTokens: weekly?.inputTokens ?? 0,
            weeklyToolCounts: weekly?.toolCounts ?? [:],
            weeklyCompactionCount: weekly?.compactions ?? 0,
            weeklySubagentsSpawned: weekly?.delegations ?? 0,
            totalCacheCreation: cacheWrite,
            totalCacheRead: cacheRead,
            totalInputTokens: input,
            cacheVelocity: 0,
            hookBlockCount: 0,
            hookBlocks: [],
            isAlive: isAlive,
            turns: [],
            subagents: subagents,
            toolCounts: toolCounts,
            compactionCount: compactions,
            contextVelocity: 0,
            longestTaskDuration: nil,
            jsonlLastModifiedAt: lastEntryDate,
            jsonlFileAge: max(0, now.timeIntervalSince(lastEntryDate))
        )
        if let model { SelfHostedModels.observe(endpoint: row.billingBaseURL, model: model, tokens: 0, identity: stableID) }
        session.runtimeModel = model
        session.runtimeProvider = provider
        session.runtimeProviderIsConfiguredOnly = served?.provider == nil && row.billingProvider == nil
        session.runtimeRoute = served?.label(selfHostedNames: selfHostedNames) ?? HermesRouteRules.label(
            provider: row.billingProvider ?? settings.provider,
            baseURL: row.billingBaseURL,
            billingMode: row.billingMode,
            selfHostedNames: selfHostedNames
        )
        session.runtimeRouting = routing
        session.runtimeEffort = effort
        session.contextWindowLimitHint = contextLimit
        session.contextCompressionThreshold = compressionThreshold
        session.reasoningTokens = selected?.reasoningTokens ?? 0
        session.apiCallCount = calls
        session.authoritativeToolCallCount = tools
        session.hasAuthoritativeTimeline = authoritativeTimelineDate != nil
        session.hasAuthoritativeOperationalStatus = hasAuthoritativeOperationalStatus
        session.hasAuthoritativeUsageTelemetry = hasAuthoritativeUsageTelemetry
        session.hasAuthoritativeWeeklyTelemetry = weekly != nil
        session.hermesProfileName = profileName
        session.hermesConversationTitle = row.sessionID == nil ? nil : row.title
        session.hermesRootIsResolved = row.sessionID == nil || row.logicalRootID != nil
        session.hermesConversation = conversation
        session.hasAuthoritativeAvailabilityTimestamp = hasAuthoritativeOperationalStatus
            && (row.endedAt != nil || row.lastActivityAt != nil)
        session.endedAt = row.endedAt
        if !showsLiveContext, let used = row.contextWindowUsed, used > 0 {
            session.contextAtEnd = used
        }
        session.sourceObservedAt = sourceObservedAt
        session.activityDetail = hasAuthoritativeOperationalStatus
            ? selected?.activityDescription?.nilIfBlank
            : "No verified Hermes session telemetry is available for this profile on this Mac."
        session.sessionSource = selected?.source?.nilIfBlank
        session.lastEntryDate = lastEntryDate
        if isAlive, let selectedID = row.sessionID {
            let owners = Set(scoped.map(\.id)).union([selectedID])
            session.backgroundTasks = HermesBackgroundProcessRules.tasks(for: owners, entries: backgroundProcesses)
            session.shellCount = session.backgroundTasks.count
        }
        return session
    }

    /// The children of one parent that survive the display cap, in spawn order.
    ///
    /// A Hermes parent accrues unbounded dead delegations. Keep active
    /// children ahead of the bounded dead history; peer decoding independently
    /// clamps malformed/oversized remote rows without losing the snapshot.
    /// Shared with the reader so only surfaced children get detailed reads.
    private nonisolated static func surfacedChildIDs(
        parentSessionID: String,
        records: [HermesSessionRules.SessionRecord],
        allowActive: Bool,
        now: Date
    ) -> [String] {
        let spawnOrdered = HermesSessionRules.subagentDescendants(
            selectedSessionID: parentSessionID,
            sessions: records
        )
        return spawnOrdered.map(\.id)
    }

    private nonisolated static func childSubagents(
        parentSessionID: String?,
        records: [HermesSessionRules.SessionRecord],
        allowActive: Bool,
        settings: ProfileSettings,
        selfHostedNames: [String: String],
        now: Date
    ) -> [SubagentInfo] {
        guard let parentSessionID else { return [] }
        let spawnOrdered = HermesSessionRules.subagentDescendants(
            selectedSessionID: parentSessionID,
            sessions: records
        )
        let liveness = spawnOrdered.map { child in
            allowActive && HermesSessionRules.isWorking(record: child, now: now)
        }
        let surfacedIDs = Set(surfacedChildIDs(
            parentSessionID: parentSessionID,
            records: records,
            allowActive: allowActive,
            now: now
        ))
        let children = zip(spawnOrdered, liveness).filter { surfacedIDs.contains($0.0.id) }
        let childRouting = settings.childRouting

        let agents: [SubagentInfo] = children.enumerated().compactMap { index, entry in
            let (child, active) = entry
            guard let tokenCount = HermesSessionRules.canonicalTokenTotal(
                input: child.inputTokens ?? 0,
                outputIncludingReasoning: child.outputTokens ?? 0,
                cacheRead: child.cacheReadTokens ?? 0,
                cacheWrite: child.cacheWriteTokens ?? 0
            ) else { return nil }
            let activeTool = activeToolName(from: child.activityDescription)
            let served = child.servedRoute
            let model = served?.model ?? child.model
            let routeProvider = served?.provider ?? child.billingProvider
            var agent = SubagentInfo(
                id: child.id,
                displayName: "Agent \(index + 1)",
                description: child.activityDescription?.nilIfBlank ?? (active ? "Working" : "Completed"),
                subagentType: "agent",
                model: model ?? "Unknown",
                tokenCount: tokenCount,
                estimatedCostUSD: child.estimatedCostUSD ?? 0,
                isActive: active,
                activeTools: activeTool.map { [$0] } ?? [],
                startDate: child.startedAt,
                lastActiveDate: active ? now : (child.endedAt ?? child.lastActivityAt ?? child.startedAt),
                didComplete: child.endedAt != nil,
                effort: child.effort,
                toolUseCount: child.toolCallCount ?? child.toolCounts.values.reduce(0, +),
                // Filled by `fillingPromptCounterContext`: a child's first call
                // or any single-call step is exact.
                contextWindowUsed: child.contextWindowUsed,
                contextWindowLimit: HermesSessionRules.childContextWindowLimit(
                    model: model,
                    provider: routeProvider,
                    baseURL: served?.baseURL ?? child.billingBaseURL,
                    declared: settings.modelContextLengths,
                    profileModel: settings.model,
                    profileContextLimit: settings.contextWindowLimit,
                    resolved: settings.resolvedContextLengths
                )
            )
            agent.toolCounts = PeerToolSummary.counts(child.toolCounts)
            agent.route = served?.label(selfHostedNames: selfHostedNames) ?? HermesRouteRules.label(
                provider: child.billingProvider,
                baseURL: child.billingBaseURL,
                billingMode: child.billingMode,
                selfHostedNames: selfHostedNames
            )
            agent.routing = HermesFallbackRules.verdict(
                served: served,
                gatewayRuntime: child.gatewayRuntime,
                primary: childRouting.primary,
                chain: childRouting.chain,
                selfHostedNames: selfHostedNames
            )
            return agent
        }
        return agents.sorted {
            let l = $0.startDate ?? .distantPast, r = $1.startDate ?? .distantPast
            return l == r ? $0.id < $1.id : l > r
        }
    }

    private nonisolated static func isRetainedSourceFresh(observedAt: Date?, now: Date) -> Bool {
        guard let observedAt else { return false }
        let age = now.timeIntervalSince(observedAt)
        return age >= 0 && age <= DomainTiming.Hermes.retainedSourceStaleAfter
    }

    /// Every profile directory present under `~/.hermes/profiles`, plus the
    /// implicit `default` profile rooted at `~/.hermes` itself. Discovery is the
    /// authority: the roster differs per machine and changes whenever the owner
    /// adds an agent, so a hardcoded list both invents rows and hides real ones.
    /// An unreadable profiles directory falls back to the fixed names rather
    /// than blanking the pane.
    private func profileDescriptors() -> (descriptors: [(name: String, url: URL)], isAuthoritative: Bool) {
        let hermesRoot = profileDiscoveryURL.deletingLastPathComponent()
        func descriptor(for name: String) -> (name: String, url: URL) {
            name == "default"
                ? (name, hermesRoot)
                : (name, profileDiscoveryURL.appendingPathComponent(name, isDirectory: true))
        }

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: profileDiscoveryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            // Fallback roster: keep the pane alive, but flag the pass as
            // non-authoritative so retained last-good generations of REAL
            // profiles absent from the fixed list (e.g. `a01`) are not evicted
            // by one transient FS error — that eviction converted protected
            // profiles to `unknown` placeholders in exactly the failure case
            // retention exists for (s111).
            return (HermesSessionRules.fallbackProfileNames.map(descriptor), false)
        }

        var names: [String] = entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { $0.lastPathComponent }
            .filter { !$0.isEmpty && $0 != "default" }
        // `default` is not a directory under `profiles/` — it is `~/.hermes`
        // itself, and only exists where that root carries its own database.
        if FileManager.default.fileExists(atPath: hermesRoot.appendingPathComponent("state.db").path) {
            names.append("default")
        }
        return (Set(names).sorted().map(descriptor), true)
    }

    /// Write time of a profile's durable database, used to retire profiles that
    /// have no gateway running and have not been touched recently.
    private func stateDatabaseModifiedAt(for profileURL: URL) -> Date? {
        try? FileManager.default.attributesOfItem(
            atPath: profileURL.appendingPathComponent("state.db").path
        )[.modificationDate] as? Date
    }

    /// The profile's `config.yaml`, read by the parse the Linux collector
    /// shares (`HermesProfileConfig`, #143).
    private func configuredProfileSettings(at configURL: URL) -> ProfileSettings? {
        var cache = settingsReadByURL[configURL] ?? StampedReadCache()
        defer { settingsReadByURL[configURL] = cache }
        return cache.value(stamp: { ScanInputStamp.file(configURL) }, read: {
            workCounts.configParses += 1
            return parseProfileSettings(at: configURL)
        })
    }

    /// Hermes' own resolved windows; a missing or unreadable file is empty
    /// (Visualizer then falls back to the config and its route rule).
    private func resolvedContextLengths(profileURL: URL) -> HermesContextLengthCache {
        let url = profileURL.appendingPathComponent(HermesContextLengthCache.fileName)
        var cache = contextLengthsReadByURL[url] ?? StampedReadCache()
        defer { contextLengthsReadByURL[url] = cache }
        return cache.value(stamp: { ScanInputStamp.file(url) }, read: {
            HermesContextLengthCache.read(profileDirectory: profileURL)
        }) ?? .empty
    }

    private func parseProfileSettings(at configURL: URL) -> ProfileSettings? {
        guard let contents = try? String(contentsOf: configURL, encoding: .utf8),
              let config = HermesProfileConfig.parse(contents) else {
            return nil
        }
        return ProfileSettings(
            model: config.model, provider: config.provider, effort: config.effort,
            fallbackActive: config.fallbackActive,
            contextWindowLimit: config.contextWindowLimit, maxOutputTokens: config.maxOutputTokens,
            compressionRatio: config.compressionRatio, codexGPTRouteAutoraise: config.codexGPTRouteAutoraise,
            compressionModelThresholds: config.compressionModelThresholds,
            compressionTokenCap: config.compressionTokenCap,
            modelContextLengths: config.modelContextLengths,
            routing: config.routing
        )
    }

    /// Plan 3's DEDICATED ledger sweep: one bounded, in-process, READ-ONLY pass
    /// over the profile's `sessions` and `session_model_usage` tables, run here
    /// on the scanner actor (never on the main actor) and completely separate
    /// from the display read below.
    ///
    /// Deliberately NOT `SQLiteBridge`: the ledger lanes need the WHOLE
    /// cumulative table, a completeness proof and typed caps, and spawning
    /// `/usr/bin/sqlite3` per profile per three-second tick to aggregate it was
    /// exactly what this replaces. The caps are explicit — rows, decoded bytes
    /// and wall time — and one extra row past a cap rejects the whole sweep
    /// instead of ingesting a truncated one.
    ///
    /// #244: the ONE definition of those caps is `HermesLedgerSweepCaps.default`,
    /// the same one the ledger round reads with. A second copy here kept the
    /// 4,000-session bound that stopped a busy profile's usage.
    private static let ledgerSweepCaps = HermesLedgerSweepCaps.default

    private func readLedgerSweep(
        profileURL: URL,
        profileName: String,
        now: Date
    ) -> HermesLedgerSweep? {
        let databaseURL = profileURL.appendingPathComponent("state.db")
        guard let sourceGeneration = Self.ledgerSourceGeneration(databaseURL: databaseURL) else {
            return nil
        }
        if let cached = ledgerSweepCacheByProfile[profileName],
           cached.sourceGeneration == sourceGeneration,
           !incrementalLedgerReader.needsReconcile(scope: profileName, now: now) {
            return cached.sweep.withOrigin(.retainedLastGood)
        }

        let read = incrementalLedgerReader.read(
            databasePath: databaseURL.path,
            profileID: profileName,
            observedAtMs: Int64((now.timeIntervalSince1970 * 1000).rounded()), scope: profileName,
            caps: Self.ledgerSweepCaps,
            isCancelled: { Task.isCancelled }
        )
        let sweep = read.sweep
        if sweep.origin == .fresh {
            incrementalLedgerReader.commit(read)
            ledgerSweepCacheByProfile[profileName] = LedgerSweepCache(
                sourceGeneration: sourceGeneration,
                sweep: sweep
            )
        }
        return sweep
    }

    /// The database's file + WAL stamp (#127: the rule moved to Core,
    /// unchanged, so the idle-read tests run it on real files).
    private nonisolated static func ledgerSourceGeneration(databaseURL: URL) -> String? {
        SourceFileStamp.databaseGeneration(databaseURL)
    }

    /// The profile's one shared session cursor (records + weekly turns).
    private func sessionCursor(_ profileName: String) -> HermesSharedSessionCursor {
        if let cursor = recordCursors[profileName] { return cursor }
        let cursor = HermesSharedSessionCursor()
        recordCursors[profileName] = cursor
        return cursor
    }

    /// Reads a profile's sessions in TWO passes, cheap-then-narrow.
    ///
    /// The three per-session `messages` subqueries (compaction count, tool
    /// counts, turn candidates) are the entire cost of this read, and they were
    /// being evaluated for all 100 returned sessions even though only the ONE
    /// selected root row consumes their results. On the owner's larger profiles
    /// that took 2-4 seconds against `SQLiteBridge`'s 3-second budget, so the
    /// read intermittently timed out; after
    /// `DomainTiming.Hermes.retainedSourceStaleAfter` of that, the profile lost
    /// its last-good generation and fell back to an `unknown` placeholder — a
    /// grey dot with no telemetry. It failed hardest exactly when the agent was
    /// BUSY, which is when the row matters most (`c001` and `p01`, the two
    /// largest databases, went grey while actively working).
    ///
    /// Splitting the read makes the metadata pass ~0.04s and the detail pass
    /// ~0.07s over the handful of sessions actually surfaced.
    private func readSessionRecords(databaseURL: URL, fallbackProfileName: String, now: Date) -> [HermesSessionRules.SessionRecord]? {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return nil }
        let sourceGeneration = Self.ledgerSourceGeneration(databaseURL: databaseURL)
        let cursor = sessionCursor(fallbackProfileName)
        if let sourceGeneration, let cached = sessionRecordsByProfile[fallbackProfileName],
           cached.sourceGeneration == sourceGeneration, cursor.isSettled(.display, at: now) {
            return cached.records
        }
        if let retry = recordRetries[fallbackProfileName], retry.stamp == sourceGeneration, now < retry.due { return nil }
        func failed() -> [HermesSessionRules.SessionRecord]? {
            let prior = recordRetries[fallbackProfileName]
            let failures = prior?.stamp == sourceGeneration ? min((prior?.failures ?? 0) + 1, 5) : 1
            recordRetries[fallbackProfileName] = (sourceGeneration, now.addingTimeInterval(min(30, pow(2, Double(failures - 1)))), failures)
            return nil
        }
        workCounts.recordReads += 1
        guard let batch = cursor.view(for: .display, databaseURL: databaseURL, now: now,
            trackedIDs: Set((sessionRecordsByProfile[fallbackProfileName]?.records ?? []).map(\.id)),
            query: recordQuery) else { return failed() }
        let changedIDs: Set<String>? = batch.fullReconcile ? nil : batch.changedIDs
        guard let records = readSessionRecordsFromDatabase(databaseURL: databaseURL, fallbackProfileName: fallbackProfileName, changedIDs: changedIDs),
              !Task.isCancelled, sourceGeneration == Self.ledgerSourceGeneration(databaseURL: databaseURL),
              sourceGeneration == batch.sourceGeneration else { return failed() }
        // #199: rows read through a shared handle that cannot prove it read
        // the file the requested path names are never acknowledged or kept
        // (no prompt samples, no cache, no retry backoff): the profile's
        // connection scope redoes this whole step on the per-query path.
        guard cursor.acknowledge(batch) else { return nil }
        let filled = fillingPromptCounterContext(records, profileName: fallbackProfileName)
        recordRetries[fallbackProfileName] = nil
        if let sourceGeneration { sessionRecordsByProfile[fallbackProfileName] = (sourceGeneration, filled) }
        return filled
    }

    private struct AdmissionRead {
        let source: HermesGatewayAdmissions.Source?
        let candidates: Admissions
    }

    private func queryGatewayAdmissions(_ records: [HermesSessionRules.SessionRecord], databaseURL: URL) -> Admissions? {
        HermesGatewayAdmissions.candidates(for: records, query: { sql in
            recordQuery(databaseURL, sql).map { Data(($0.isEmpty ? "[]" : $0).utf8) }
        })
    }

    private func readGatewayAdmissions(_ records: [HermesSessionRules.SessionRecord], profileName: String,
                                       profileURL: URL) -> AdmissionRead? {
        let databaseURL = profileURL.appendingPathComponent("state.db")
        guard let source = HermesGatewayAdmissions.Source(database: databaseURL) else { return nil }
        let ids = Set(records.map(\.id))
        var cache = admissionReads[profileName] ?? StampedReadCache()
        defer { admissionReads[profileName] = cache }
        let candidates = cache.value(stamp: {
            Self.ledgerSourceGeneration(databaseURL: databaseURL).map { AdmissionReadKey(database: $0, sessionIDs: ids) }
        }, read: { queryGatewayAdmissions(records, databaseURL: databaseURL) })
        return candidates.map { AdmissionRead(source: source, candidates: $0) }
    }

    private func readSessionRecordsFromDatabase(databaseURL: URL, fallbackProfileName: String, changedIDs: Set<String>? = nil) -> [HermesSessionRules.SessionRecord]? {
        let metadataSQL = changedIDs.map { Self.sessionMetadataSelection + " WHERE s.id IN (\(HermesSessionReadCursor.sqlList($0))) AND s.archived=0 LIMIT 4097;" } ?? Self.sessionMetadataQuery
        guard let output = recordQuery(databaseURL, metadataSQL), let data = output.data(using: .utf8),
            let decoded = HermesSessionRules.decodeSQLiteSessionRows(
                data,
                fallbackProfileName: fallbackProfileName
            ) else { return nil }
        workCounts.metadataRows += decoded.count
        let retained = changedIDs.map { ids in
            (sessionRecordsByProfile[fallbackProfileName]?.records ?? []).filter { !ids.contains($0.id) }
        } ?? []
        let merged = decoded + retained

        guard merged.count <= 4096, !Task.isCancelled else { return nil }
        let known = Set(merged.map(\.id))
        let missing = Set(merged.compactMap(\.parentSessionID)).subtracting(known)
        var complete = merged
        if !missing.isEmpty {
            let list = missing.sorted().map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ",")
            let sql = Self.ancestorMetadataPrefix.replacingOccurrences(of: "{{PARENT_IDS}}", with: list)
                + "\n" + Self.sessionMetadataSelection
                + " WHERE s.id IN (SELECT id FROM ancestors) LIMIT 4097;"
            guard let output = SQLiteBridge.query(databaseURL: databaseURL, sql: sql),
                  let data = output.data(using: .utf8),
                  let ancestors = HermesSessionRules.decodeSQLiteSessionRows(data.isEmpty ? Data("[]".utf8) : data, fallbackProfileName: fallbackProfileName),
                  ancestors.count <= 4096, !Task.isCancelled else { return nil }
            complete.append(contentsOf: ancestors.filter { !known.contains($0.id) })
            guard complete.count <= 4096 else { return nil }
        }
        let humanIDs = Set(decoded.filter { !$0.countsAsDelegation && $0.source != "subagent" && $0.endReason != "session_reset" }.map(\.id))
        if !humanIDs.isEmpty {
            let list = humanIDs.sorted().map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ",")
            let sql = """
            WITH RECURSIVE descendants(id) AS (
                SELECT id FROM sessions WHERE id IN (\(list))
                UNION
                SELECT s.id FROM sessions s JOIN descendants d ON s.parent_session_id=d.id
                WHERE s.source='subagent' LIMIT 4097
            )
            """ + "\n" + Self.sessionMetadataSelection + " WHERE s.id IN (SELECT id FROM descendants) AND s.id NOT IN (\(HermesSessionReadCursor.sqlList(Set(complete.map(\.id))))) LIMIT 4097;"
            if let output = SQLiteBridge.query(databaseURL: databaseURL, sql: sql),
               let data = output.data(using: .utf8),
               let descendants = HermesSessionRules.decodeSQLiteSessionRows(data.isEmpty ? Data("[]".utf8) : data, fallbackProfileName: fallbackProfileName),
               descendants.count <= 4096 {
                let known = Set(complete.map(\.id))
                complete.append(contentsOf: descendants.filter { !known.contains($0.id) })
            }
        }
        guard let records = Self.fillingTurnLeases(complete, databaseURL: databaseURL) else { return nil }

        let detailIDs = Self.detailSessionIDs(
            profileName: fallbackProfileName,
            records: records,
            now: Date()
        ).filter { changedIDs == nil || changedIDs!.contains($0) || !known.contains($0) }
        guard !detailIDs.isEmpty else { return records }

        // Detail is an ENRICHMENT, not a precondition. If this pass fails the
        // row still carries status, context, tokens and cost; only the tool
        // breakdown and turn-start refine. Returning nil here would reinstate
        // the whole-profile blackout this split exists to remove.
        //
        // The served-route column reads `session_model_usage.task` (Hermes'
        // v22 schema). A database without it fails that statement at prepare
        // time, so the pass is retried without the column rather than losing
        // the tool breakdown too.
        func details(includeServedRoute: Bool) -> [String: HermesSessionRules.SessionDetail]? {
            guard let output = SQLiteBridge.query(
                databaseURL: databaseURL,
                sql: Self.sessionDetailQuery(ids: detailIDs, includeServedRoute: includeServedRoute)
            ), let data = output.data(using: .utf8) else { return nil }
            return HermesSessionRules.decodeSQLiteSessionDetails(data)
        }
        guard let details = details(includeServedRoute: true) ?? details(includeServedRoute: false) else {
            // Missing optional legacy message fields are a deterministic lack
            // of enrichment. A transient error on a supported schema is NOT a
            // settled metadata-only generation: retry with bounded backoff.
            guard let schema = SQLiteBridge.query(databaseURL: databaseURL, sql: "PRAGMA table_info(messages);"),
                  let columns = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [[String: Any]] else { return nil }
            let names = Set(columns.compactMap { $0["name"] as? String })
            let required: Set<String> = ["session_id", "role", "content", "timestamp", "tool_name", "tool_calls", "active", "compacted", "display_kind"]
            return required.isSubset(of: names) ? nil : records
        }

        workCounts.detailRows += details.count
        return records.map { record in
            guard let detail = details[record.id] else { return record }
            return record.mergingDetail(detail)
        }
    }

    /// A missing table is older stock Hermes; failure of an existing table
    /// retains the last-good generation instead of trusting background labels.
    /// Read only session keys and dates, never holder/process metadata.
    private nonisolated static func fillingTurnLeases(
        _ records: [HermesSessionRules.SessionRecord], databaseURL: URL
    ) -> [HermesSessionRules.SessionRecord]? {
        guard let schema = SQLiteBridge.query(databaseURL: databaseURL, sql: "SELECT COUNT(*) AS count FROM sqlite_master WHERE type='table' AND name='session_turn_leases';"),
              let rows = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [[String: Int]],
              let count = rows.first?["count"] else { return nil }
        guard count > 0 else { return records }
        guard let json = SQLiteBridge.query(databaseURL: databaseURL, sql: "SELECT conversation_id AS conversationID, acquired_at AS acquiredAt, expires_at AS expiresAt FROM session_turn_leases ORDER BY conversation_id LIMIT 4097;") else { return nil }
        struct Lease: Decodable { let conversationID: String; let acquiredAt: Double; let expiresAt: Double }
        let data = Data((json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "[]" : json).utf8)
        guard let leases = try? JSONDecoder().decode([Lease].self, from: data), leases.count <= 4096,
              Set(leases.map(\.conversationID)).count == leases.count,
              leases.allSatisfy({ $0.acquiredAt.isFinite && $0.expiresAt.isFinite && $0.expiresAt > $0.acquiredAt }) else { return nil }
        let byLeaseID = Dictionary(uniqueKeysWithValues: leases.map { ($0.conversationID, $0) })
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return records.map { original in
            var record = original
            var ancestor = original
            var visited: Set<String> = [original.id]
            // Stock Hermes walks compression parents only and stops at
            // parent-bound branch/delegate/reset markers or tool children.
            for _ in 0..<128 {
                guard !ancestor.isTurnLeaseBoundary,
                      let parentID = ancestor.parentSessionID,
                      let parent = byID[parentID], parent.endReason == "compression",
                      HermesSessionRules.isSubagentSource(ancestor.source) == HermesSessionRules.isSubagentSource(parent.source),
                      visited.insert(parentID).inserted else { break }
                ancestor = parent
            }
            let lease = byLeaseID[ancestor.id]
            record.turnLeaseObserved = true
            record.turnLeaseAcquiredAt = lease.map { Date(timeIntervalSince1970: $0.acquiredAt) }
            record.turnLeaseExpiresAt = lease.map { Date(timeIntervalSince1970: $0.expiresAt) }
            return record
        }
    }

    /// Gives a gateway-less session (e.g. the headless local-worker) the exact
    /// prompt size of its latest call, recovered from a single-call step in
    /// its cumulative counters (`PromptCounterSample`). A gateway reading
    /// always wins. Samples are kept per profile for the sessions this read
    /// returned, so the map cannot grow past one scan's row set. The fill is
    /// shared with the Linux collector (`PromptCounterSample.filling`, #143).
    private func fillingPromptCounterContext(
        _ records: [HermesSessionRules.SessionRecord],
        profileName: String
    ) -> [HermesSessionRules.SessionRecord] {
        let result = HermesSessionRules.PromptCounterSample.filling(
            records, previous: promptCounterSamplesByProfile[profileName] ?? [:])
        promptCounterSamplesByProfile[profileName] = result.samples
        persistPromptSamplesIfChanged()
        return result.records
    }

    /// The sessions whose message-derived detail is actually consumed: the
    /// selected root row, plus the children that will survive the display cap.
    /// A child that misses the set only loses its `toolCounts` FALLBACK — its
    /// `toolCallCount` column is authoritative and comes from the cheap pass.
    private nonisolated static func detailSessionIDs(
        profileName: String,
        records: [HermesSessionRules.SessionRecord],
        now: Date
    ) -> [String] {
        var selected: Set<String> = []
        for group in HermesConversationRules.resolve(profileName: profileName, records: records) {
            selected.formUnion(HermesSessionRules.conversationRecords(
                selectedSessionID: group.current.id, sessions: records).map(\.id))
        }
        return selected.sorted()
    }

    /// UNION deduplicates IDs (including cycles); the recursive term has a
    /// hard row budget. This reads no transcript/message content and never
    /// marks historical ancestors as live.
    private static let ancestorMetadataPrefix = """
    WITH RECURSIVE ancestors(id) AS (
        SELECT id FROM sessions WHERE id IN ({{PARENT_IDS}})
        UNION
        SELECT s.parent_session_id FROM sessions s JOIN ancestors a ON s.id=a.id
         WHERE s.parent_session_id IS NOT NULL LIMIT 4097
    )
    """

    private static let sessionMetadataSelection = """
    SELECT s.id AS id,
           s.profile_name AS profileName,
           s.title AS title,
           s.source AS source,
           s.started_at AS startedAt,
           s.ended_at AS endedAt,
           s.end_reason AS endReason,
           s.last_activity_at AS lastActivityAt,
           s.model AS model,
           s.model_config AS modelConfig,
           s.billing_provider AS billingProvider,
           s.billing_base_url AS billingBaseURL,
           s.billing_mode AS billingMode,
           s.api_call_count AS apiCallCount,
           s.tool_call_count AS toolCallCount,
           s.input_tokens AS inputTokens,
           s.output_tokens AS outputTokens,
           s.cache_read_tokens AS cacheReadTokens,
           s.cache_write_tokens AS cacheWriteTokens,
           s.estimated_cost_usd AS estimatedCostUSD,
           s.last_activity_description AS activityDescription,
           s.parent_session_id AS parentSessionID,
           s.reasoning_tokens AS reasoningTokens,
           (SELECT COUNT(*) FROM messages m WHERE m.session_id=s.id) AS messageCount,
           routing.contextWindowUsed AS contextWindowUsed
      FROM sessions s
      LEFT JOIN (
          SELECT json_extract(gr.entry_json, '$.session_id') AS sessionID,
                 MAX(CAST(json_extract(gr.entry_json, '$.last_prompt_tokens') AS INTEGER)) AS contextWindowUsed
            FROM gateway_routing gr
           WHERE json_valid(gr.entry_json)
           GROUP BY json_extract(gr.entry_json, '$.session_id')
      ) routing ON routing.sessionID=s.id
    """

    private static let sessionMetadataQuery = sessionMetadataSelection + """
     WHERE s.id IN (
         SELECT id FROM (SELECT id FROM sessions WHERE archived=0 AND ended_at IS NULL LIMIT 4097)
         UNION
         SELECT id FROM (SELECT id FROM sessions WHERE archived=0 AND ended_at IS NOT NULL
                        ORDER BY COALESCE(last_activity_at, ended_at, started_at) DESC LIMIT 100)
     )
     ORDER BY COALESCE(s.last_activity_at, s.ended_at, s.started_at) DESC
     LIMIT 4097;
    """

    /// The message-derived columns, restricted to the surfaced sessions.
    ///
    /// `content` is truncated to `turnCandidateContentPrefixBytes`: the Swift
    /// side only asks whether the text is blank or begins with one of a handful
    /// of synthetic-message markers, so shipping whole message bodies moved
    /// megabytes per scan for a prefix test.
    ///
    /// `servedRouteJSON` (s129) is the newest MAIN-LOOP (`task = ''`)
    /// `session_model_usage` row: the route the latest call actually took.
    /// The `sessions` billing columns keep the first accounted route instead.
    private nonisolated static func sessionDetailQuery(ids: [String], includeServedRoute: Bool) -> String {
        let list = ids
            .map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }
            .joined(separator: ",")
        let servedRoute = includeServedRoute ? """
               printf('%s', COALESCE((
                   SELECT json_object(
                       'provider', u.billing_provider,
                       'baseURL', u.billing_base_url,
                       'model', u.model,
                       'billingMode', u.billing_mode
                   )
                     FROM session_model_usage u
                    WHERE u.session_id=s.id
                      AND u.task=''
                    ORDER BY u.last_seen DESC
                    LIMIT 1
               ), '')) AS servedRouteJSON,

        """ : ""
        return """
        SELECT s.id AS id,
        \(servedRoute)       (SELECT COUNT(*)
                  FROM messages cm
                 WHERE cm.session_id=s.id
                   AND cm.role='user'
                   AND cm.content LIKE '[CONTEXT COMPACTION%') AS compactionCount,
               printf('%s', COALESCE((
                   SELECT json_group_object(tool_name, call_count)
                     FROM (
                         SELECT m.tool_name AS tool_name, COUNT(*) AS call_count
                           FROM messages m
                          WHERE m.session_id=s.id
                            AND m.role='tool'
                            AND m.tool_name IS NOT NULL
                            AND m.tool_name != ''
                            AND COALESCE(m.compacted, 0)=0
                            AND COALESCE(m.active, 0)=1
                          GROUP BY m.tool_name
                     )
               ), '{}')) AS toolCountsJSON,
               printf('%s', COALESCE((
                   SELECT json_group_array(json_object(
                       'timestamp', timestamp,
                       'content', content,
                       'displayKind', display_kind
                   ))
                     FROM (
                         SELECT um.timestamp,
                                substr(um.content, 1, \(HermesSessionRules.turnCandidateContentPrefixBytes)) AS content,
                                um.display_kind
                           FROM messages um
                          WHERE um.session_id=s.id
                            AND um.role='user'
                            AND COALESCE(um.compacted, 0)=0
                            AND COALESCE(um.active, 0)=1
                          ORDER BY um.timestamp DESC
                          LIMIT 64
                     )
               ), '[]')) AS turnCandidatesJSON
          FROM sessions s
         WHERE s.id IN (\(list));
        """
    }

    private struct ProcessIdentity: Equatable {
        let executablePath: String
        let startedSeconds: UInt64
        let startedMicroseconds: UInt64
        let pointerByteWidth: Int
    }

    private func runningGatewayProfiles(knownProfiles: Set<String>, processTable: [ProcessTableEntry]?) -> Set<String>? {
        if let gatewayProfileReader { return gatewayProfileReader(knownProfiles) }
        // #134: this user's processes from one in-process read of the kernel's
        // process table — the rows `ps -x -o pid=` printed — instead of a
        // `/bin/ps` child on every three-second scan. Unreadable or over the
        // bound is unavailable (nil), as a failed or over-long `ps` was.
        guard let table = processTable,
              let pids = ProcessTableRules.bounded(
                  ProcessTableRules.pids(ownedBy: UInt32(getuid()), in: table),
                  maximumCount: DomainTiming.Hermes.processListPIDLimit
              ) else {
            return nil
        }

        gatewayObservations = gatewayObservations.filter { pids.contains($0.key) }
        var observations: [HermesSessionRules.GatewayProcessObservation] = []
        for pid in pids {
            guard let firstIdentity = processIdentity(for: pid) else { continue }
            guard HermesSessionRules.isExpectedGatewayExecutable(firstIdentity.executablePath) else { continue }
            let decodedArguments = kernelArguments(for: pid, pointerByteWidth: firstIdentity.pointerByteWidth)
            if let decoded = decodedArguments, let argvZero = decoded.arguments.first,
               let cached = gatewayObservations[pid], cached.identity == firstIdentity,
               cached.executable == decoded.executablePath,
               cached.observation.arguments == Array(decoded.arguments.dropFirst()),
               cached.stamps == [ScanInputStamp.file(URL(fileURLWithPath: argvZero)),
                                 ScanInputStamp.file(URL(fileURLWithPath: decoded.executablePath))],
               processIdentity(for: pid) == firstIdentity {
                observations.append(cached.observation)
                continue
            }
            guard let decoded = decodedArguments,
                  let secondIdentity = processIdentity(for: pid),
                  firstIdentity == secondIdentity,
                  canonicalPath(decoded.executablePath) == canonicalPath(firstIdentity.executablePath) else {
                // A readable command line outside the supported gateway
                // launch grammars cannot be a gateway, whatever its executable
                // path says. A Hermes-owned helper (e.g. a profile's uv-managed
                // browser daemon, launched through a venv symlink) must not
                // blank the all conversations into unknown grey blobs (2026-10-09).
                if let decoded = kernelArguments(for: pid, pointerByteWidth: firstIdentity.pointerByteWidth),
                   !HermesSessionRules.mayBeGatewayModuleInvocation(Array(decoded.arguments.dropFirst())) {
                    continue
                }
                // Only a process that could plausibly BE a Hermes gateway may
                // invalidate the whole enumeration — there "unverifiable" may
                // mean "our gateway changed incarnation mid-read", so retaining
                // the last-good publication is right.
                if isHermesOwnedExecutable(firstIdentity.executablePath) { return nil }
                continue
            }
            let arguments = Array(decoded.arguments.dropFirst())
            // A Hermes-owned child can inherit the venv's Python executable
            // while using a relative argv[0]. If its stable, kernel-decoded
            // command is unrelated to the CLI module, it cannot be a gateway
            // and must not turn the all conversations into unknown blobs.
            guard HermesSessionRules.mayBeGatewayModuleInvocation(arguments) else { continue }
            guard let argvZero = decoded.arguments.first,
                  argvZero.hasPrefix("/"),
                  canonicalPath(argvZero) == canonicalPath(firstIdentity.executablePath) else {
                if isHermesOwnedExecutable(firstIdentity.executablePath) { return nil }
                continue
            }
            let observation = HermesSessionRules.GatewayProcessObservation(
                pid: pid,
                executablePath: firstIdentity.executablePath,
                arguments: arguments
            )
            let stamps = [ScanInputStamp.file(URL(fileURLWithPath: argvZero)),
                          ScanInputStamp.file(URL(fileURLWithPath: decoded.executablePath))]
            if stamps.allSatisfy({ $0 != nil && $0 != "missing" }) {
                gatewayObservations[pid] = (firstIdentity, observation, decoded.executablePath, stamps)
            }
            observations.append(observation)
        }
        return HermesSessionRules.runningGatewayProfiles(
            from: observations,
            knownProfiles: knownProfiles
        )
    }

    private struct LiveGatewayLock {
        let value: HermesSessionRules.GatewayLock
        let stamp: String
    }

    /// Profiles whose `gateway.lock` names a still-running gateway process
    /// (same PID, same start time, Python executable, this profile's home).
    private func lockedGatewayProfiles(_ descriptors: [(name: String, url: URL)]) -> [String: LiveGatewayLock] {
        var result: [String: LiveGatewayLock] = [:]
        for descriptor in descriptors {
            let lockURL = descriptor.url.appendingPathComponent("gateway.lock")
            let stamp = ScanInputStamp.file(lockURL)
            var cache = lockFilesByURL[lockURL] ?? StampedReadCache()
            let locks = cache.value(stamp: { ScanInputStamp.file(lockURL) }, read: {
                if ScanInputStamp.file(lockURL) == "missing" { return [] }
                // Only a regular file is a lock (never follow a link or open a
                // FIFO/device): the same rule as before the cache. A failed
                // read is nil: never cached, retried next round.
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: lockURL.path),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let data = try? Data(contentsOf: lockURL) else { return nil }
                workCounts.lockParses += 1
                return HermesSessionRules.parseGatewayLock(data).map { [$0] } ?? []
            })
            lockFilesByURL[lockURL] = cache
            guard let lock = locks?.first, let stamp, ScanInputStamp.file(lockURL) == stamp else { continue }
            let identity = processIdentity(for: lock.pid)
            let started = identity.map { Double($0.startedSeconds) + Double($0.startedMicroseconds) / 1_000_000 }
            if HermesSessionRules.gatewayLockIsLive(lock, profileHome: descriptor.url.path,
                                                    processStartedAt: started,
                                                    processExecutablePath: identity?.executablePath) {
                result[descriptor.name] = LiveGatewayLock(value: lock, stamp: stamp)
            }
        }
        return result
    }

    private func kernelArguments(
        for pid: Int,
        pointerByteWidth: Int
    ) -> HermesKernelArguments.Decoded? {
        guard pid > 0, pid <= Int(Int32.max) else { return nil }

        var argMaxMIB = [Int32(CTL_KERN), Int32(KERN_ARGMAX)]
        var argMax: CInt = 0
        var argMaxSize = MemoryLayout<CInt>.size
        guard sysctl(&argMaxMIB, u_int(argMaxMIB.count), &argMax, &argMaxSize, nil, 0) == 0,
              argMax > 0,
              argMax <= 2 * 1024 * 1024 else { return nil }

        var mib = [Int32(CTL_KERN), Int32(KERN_PROCARGS2), Int32(pid)]
        var data = Data(count: Int(argMax) + MemoryLayout<CInt>.size)
        var actualSize = data.count
        let status = data.withUnsafeMutableBytes { buffer in
            sysctl(&mib, u_int(mib.count), buffer.baseAddress, &actualSize, nil, 0)
        }
        guard status == 0, actualSize >= MemoryLayout<CInt>.size, actualSize <= data.count else {
            return nil
        }
        data.count = actualSize
        return HermesKernelArguments.parseKernProcArgs2(data, pointerByteWidth: pointerByteWidth)
    }

    private func processIdentity(for pid: Int) -> ProcessIdentity? {
        guard pid > 0, pid <= Int(Int32.max) else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = MemoryLayout<proc_bsdinfo>.size
        let readSize = withUnsafeMutableBytes(of: &info) { buffer in
            proc_pidinfo(
                Int32(pid),
                PROC_PIDTBSDINFO,
                0,
                buffer.baseAddress,
                Int32(buffer.count)
            )
        }
        guard readSize == Int32(expectedSize),
              let path = executablePath(for: pid) else { return nil }
        let is64Bit = (info.pbi_flags & UInt32(PROC_FLAG_LP64)) != 0
        return ProcessIdentity(
            executablePath: path,
            startedSeconds: UInt64(info.pbi_start_tvsec),
            startedMicroseconds: UInt64(info.pbi_start_tvusec),
            pointerByteWidth: is64Bit ? 8 : 4
        )
    }

    private func executablePath(for pid: Int) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * 1024)
        let length = proc_pidpath(Int32(pid), &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Whether an executable lives inside the Hermes installation tree, i.e.
    /// whether this process could plausibly be one of Hermes' own gateways.
    private func isHermesOwnedExecutable(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let root = canonicalPath(profileDiscoveryURL.deletingLastPathComponent().path)
        return canonicalPath(path).hasPrefix(root + "/")
    }

    private nonisolated static func activeToolName(from description: String?) -> String? {
        guard let description = description?.nilIfBlank else { return nil }
        let lower = description.lowercased()
        guard let range = lower.range(of: "executing tool:") else { return nil }
        return String(description[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
    }


    private nonisolated static func displayProfileName(_ profileName: String) -> String {
        HermesSessionRules.profileDisplayName(profileName)
    }
}

private enum ProcessBridge {
    nonisolated static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) -> String? {
        guard let data = BoundedProcessOutput.read(
            executable: executable,
            arguments: arguments,
            timeout: timeout,
            maximumBytes: 8 * 1024 * 1024,
            isCancelled: { Task.isCancelled }
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private enum SQLiteBridge {
    nonisolated static func query(databaseURL: URL, sql: String) -> String? {
        ReadOnlySQLiteQuery.query(databaseURL: databaseURL, sql: sql)
    }
}

private extension String {
    nonisolated var nilIfBlank: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
