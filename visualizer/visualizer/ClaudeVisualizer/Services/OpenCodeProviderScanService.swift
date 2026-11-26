import Foundation
import Darwin
import ClaudeVisualizerCore

/// Read-only scanner for OpenCode's local SQLite session store.
///
/// OpenCode owns `~/.local/share/opencode/opencode.db` and keeps it open while
/// it runs, so Visualizer only ever reads it, bounded and tolerantly — the IO
/// policy lives in `OpenCodeSessionReader` (Core). This service performs the
/// disk half (locate, read, split roots from child sessions, sum the week's
/// message rows) and materializes the same `ClaudeSession` rows the Codex and
/// Hermes lanes publish.
///
/// Liveness is OBSERVED, exactly as the Hermes lane observes its gateway
/// processes: a row is live only when an `opencode` process is running (read
/// from the kernel's process table, never from argv text) AND the row's own
/// recorded activity is recent. A row that is not observed-live exports the
/// non-live status; a row whose process evidence could not be gathered at all
/// exports `unknown` rather than a confident `dead`.
actor OpenCodeProviderScanService {

    struct Snapshot: Sendable {
        /// Unarchived, in-play root sessions, newest activity first.
        let roots: [OpenCodeSessionReader.Row]
        /// Child sessions (`parent_id`) keyed by parent, in spawn order.
        let childrenByParent: [String: [OpenCodeSessionReader.Row]]
        var observedAt: Date
        /// False when the database is absent or unreadable this tick. The lane
        /// then publishes nothing rather than retaining or inventing rows.
        let wasReadable: Bool
        /// True when only the reduced column set could be read (metrics zero).
        let schemaDegraded: Bool
        /// Session rows the reader dropped for a malformed identity or
        /// timestamp. Non-zero means the rest of the table published normally
        /// and part of it did not — never that the lane is blank.
        let skippedMalformedRows: Int
        /// An `opencode` process was observed in this scan's process listing.
        let openCodeProcessRunning: Bool
        /// False when the process listing itself could not be obtained, so no
        /// OpenCode row can be confirmed live OR confirmed closed.
        let processObservationIsAuthoritative: Bool
        /// Per-root weekly split from `message` rows: an exact sum, or an
        /// explicit "unavailable". Never an approximation.
        let weeklyBySession: [String: OpenCodeSessionRules.WeekSplit]
        /// Plan 4's ledger observation of THIS generation.
        ///
        /// Present only for a generation this scan actually read: `nil` on the
        /// absent/unreadable path (which publishes no rows at all), and a
        /// RELABELLED `retainedLastGood` copy on a cache hit, because a retained
        /// generation is not a fresh read of anything. The ledger commit seam
        /// refuses every non-eligible origin, so a cached generation can never
        /// advance the ledger.
        var ledgerSweep: OpenCodeLedgerSweep?
        /// Each root's latest finished call's prompt size, and the model's
        /// context limit when OpenCode's catalogue or config declares one.
        var latestPromptTokensBySession: [String: Int] = [:]
        var contextLimitBySession: [String: Int] = [:]
        /// The WHOLE calendar week read from the database (s127): every session
        /// with a message in the window, roots and children, closed or live.
        /// The weekly browser, the lane's weekly totals and the rollover archive
        /// come from this — never from the live roster above, which only holds
        /// what is running right now. nil when the week could not be read.
        var week: OpenCodeWeeklyReader.Week?
        var revision: Int = 0

        static func absent(now: Date) -> Snapshot {
            Snapshot(
                roots: [],
                childrenByParent: [:],
                observedAt: now,
                wasReadable: false,
                schemaDegraded: false,
                skippedMalformedRows: 0,
                openCodeProcessRunning: false,
                processObservationIsAuthoritative: false,
                weeklyBySession: [:],
                ledgerSweep: nil
            )
        }
    }

    static var defaultDatabaseURL: URL {
        SourceRegistry.current.primary(.opencode).root.appendingPathComponent("opencode.db")
    }

    /// The week's upper bound. The calendar week, not `now`, so the query range
    /// does not grow with the clock and the cache key stays stable for the whole
    /// week.
    static let weekLength: TimeInterval = 7 * 24 * 60 * 60

    private let databaseURL: URL
    private let databasePath: String
    private let registryReader: @Sendable () -> SourceRegistry

    /// Last read, keyed by the database generation it was taken from.
    ///
    /// The `session` table has no index on `time_updated`, so `ORDER BY
    /// time_updated DESC` is a full scan + sort, and the message window is
    /// another per-session range scan on top. Without this guard the three-second
    /// scan loop paid both on every tick for a database that had not changed.
    private var lastRead: ReadCache?
    private var assembled: (key: AssemblyKey, snapshot: Snapshot)?
    private(set) var assemblyCount = 0
    private var absentRevision: Int?
    /// The week the stable absence was last published for (#150 review 3): a
    /// new week is a new generation even with no database, so the caller's
    /// Monday rollover (archive + reset) still runs.
    private var absentWeekStart: Date?
    private struct AssemblyKey: Equatable {
        let fingerprint: OpenCodeSessionReader.DatabaseFingerprint
        let weekStart: Date
        let catalog: [String]?
        let processRunning: Bool
        let authoritative: Bool
        let clockFlags: [Bool]
    }

    private struct ReadCache {
        let fingerprint: OpenCodeSessionReader.DatabaseFingerprint
        let weekStart: Date
        let rows: [OpenCodeSessionReader.Row]
        let weeklyBySession: [String: OpenCodeSessionRules.WeekSplit]
        let schemaDegraded: Bool
        let skippedMalformedRows: Int
        /// The ledger sweep taken on the read that filled this cache.
        var ledgerSweep: OpenCodeLedgerSweep?
        let latestPromptTokensBySession: [String: Int]
        let week: OpenCodeWeeklyReader.Week?
    }

    /// OpenCode's model catalogue + user config, re-parsed only when either
    /// file's generation changes (models.json is ~5 MB).
    private var contextCatalog: (generation: [String], catalog: OpenCodeContextRules.Catalog)?

    private func currentContextCatalog() -> OpenCodeContextRules.Catalog {
        let registry = registryReader()
        let files = [
            registry.cacheHome.appendingPathComponent("opencode/models.json"),
            registry.configHome.appendingPathComponent("opencode/opencode.jsonc"),
            registry.configHome.appendingPathComponent("opencode/opencode.json"),
        ]
        let attributes = files.map { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        let generation = attributes.map { attrs -> String in
            guard let attrs else { return "-" }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? -1
            let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
            return "\(size)@\(modified)"
        }
        if let cached = contextCatalog, cached.generation == generation { return cached.catalog }
        func read(_ index: Int) -> Data? {
            guard let size = (attributes[index]?[.size] as? NSNumber)?.intValue,
                  size <= OpenCodeContextRules.maximumCatalogBytes else { return nil }
            return try? Data(contentsOf: files[index])
        }
        let catalog = OpenCodeContextRules.catalog(
            modelsJSON: read(0),
            configJSON: read(1) ?? read(2)
        )
        contextCatalog = (generation, catalog)
        return catalog
    }

    init(databaseURL: URL = OpenCodeProviderScanService.defaultDatabaseURL,
         registryReader: @escaping @Sendable () -> SourceRegistry = { .current }) {
        self.databaseURL = databaseURL
        self.databasePath = databaseURL.path
        self.registryReader = registryReader
    }

    func scan(weekStart: Date, now: Date = Date(), processTable: [ProcessTableEntry]? = KernelProcessTable.snapshot()) async -> Snapshot {
        guard !Task.isCancelled else { return .absent(now: now) }

        // Process evidence is NEVER cached. An `opencode` process can start or
        // stop without the database changing by a byte, and liveness must not go
        // stale behind the change guard.
        let observations = OpenCodeProcessReader.runningProcesses(processTable: processTable)
        let processObservationIsAuthoritative = observations != nil
        let openCodeProcessRunning = observations.map(OpenCodeSessionRules.isOpenCodeRunning(in:)) ?? false

        let contextCatalog = currentContextCatalog()

        func assemble(_ cache: ReadCache, ledgerSweep: OpenCodeLedgerSweep?) -> Snapshot {
            let clockFlags = cache.rows.flatMap { row -> [Bool] in
                let age = now.timeIntervalSince(row.updatedAt)
                return [age >= -5, age <= DomainTiming.OpenCode.liveActivityWindow,
                        age >= -DomainTiming.OpenCode.liveActivityWindow,
                        OpenCodeSessionRules.isRostered(row, now: now)]
            }
            let key = AssemblyKey(fingerprint: cache.fingerprint, weekStart: cache.weekStart,
                                  catalog: self.contextCatalog?.generation,
                                  processRunning: openCodeProcessRunning,
                                  authoritative: processObservationIsAuthoritative, clockFlags: clockFlags)
            if let assembled, assembled.key == key {
                var snapshot = assembled.snapshot
                snapshot.observedAt = now
                snapshot.ledgerSweep = ledgerSweep
                return snapshot
            }
            assemblyCount += 1
            // The roster is gated by THIS scan's process evidence — never a
            // cached answer: an authoritative listing with no `opencode`
            // process publishes zero live roots immediately, a running process
            // narrows the roster to the live activity window, and an unreadable
            // listing keeps the fail-closed recency roster (status `unknown`).
            let roots = OpenCodeSessionRules.rosterRoots(
                cache.rows,
                now: now,
                openCodeProcessRunning: openCodeProcessRunning,
                processObservationIsAuthoritative: processObservationIsAuthoritative
            )
            var childrenByParent: [String: [OpenCodeSessionReader.Row]] = [:]
            var weeklyBySession: [String: OpenCodeSessionRules.WeekSplit] = [:]
            for root in roots {
                let children = OpenCodeSessionRules.children(of: root.id, rows: cache.rows, now: now)
                if !children.isEmpty { childrenByParent[root.id] = children }
                // A root the cached weekly read did not cover reads as
                // unavailable, never as an exact zero.
                weeklyBySession[root.id] = cache.weeklyBySession[root.id] ?? .unavailable
            }
            var snapshot = Snapshot(
                roots: roots,
                childrenByParent: childrenByParent,
                observedAt: now,
                wasReadable: true,
                schemaDegraded: cache.schemaDegraded,
                skippedMalformedRows: cache.skippedMalformedRows,
                openCodeProcessRunning: openCodeProcessRunning,
                processObservationIsAuthoritative: processObservationIsAuthoritative,
                weeklyBySession: weeklyBySession,
                ledgerSweep: ledgerSweep
            )
            snapshot.week = cache.week
            let catalog = contextCatalog
            for root in roots {
                if let prompt = cache.latestPromptTokensBySession[root.id] {
                    snapshot.latestPromptTokensBySession[root.id] = prompt
                }
                if let limit = OpenCodeContextRules.contextLimit(modelIdentity: root.model, catalog: catalog) {
                    snapshot.contextLimitBySession[root.id] = limit
                }
            }
            snapshot.revision = assemblyCount
            assembled = (key, snapshot)
            return snapshot
        }

        guard let fingerprint = OpenCodeSessionReader.databaseFingerprint(databasePath: databasePath) else {
            // No database file: OpenCode is not present on this Mac (or moved
            // its store). Drop the cache so a reappearing file is re-read.
            lastRead = nil
            assembled = nil
            // Verified absence is stable too. A failed stat/read is not an
            // absent database and must remain retryable on the next round.
            let absence = ScanInputStamp.file(databaseURL)
            if absence != "missing" || absentRevision == nil || absentWeekStart != weekStart {
                assemblyCount += 1
                absentRevision = absence == "missing" ? assemblyCount : nil
                absentWeekStart = absence == "missing" ? weekStart : nil
            }
            var absent = Snapshot.absent(now: now)
            absent.revision = assemblyCount
            return absent
        }
        absentRevision = nil
        absentWeekStart = nil
        if let cached = lastRead, cached.fingerprint == fingerprint, cached.weekStart == weekStart {
            // A cache HIT is the same generation, but it is not a fresh READ of
            // it: the copy is relabelled so the ledger seam can never treat
            // cached evidence as this tick's evidence. The relabel is the only
            // transformation — a retained sweep keeps its facts, its windows and
            // its degradations.
            return assemble(
                cached,
                ledgerSweep: cached.ledgerSweep.map { $0.origin == .fresh ? $0.withOrigin(.retainedLastGood) : $0 }
            )
        }

        let outcome = OpenCodeSessionReader.readSessions(databasePath: databasePath)
        guard outcome.wasReadable else {
            lastRead = nil
            assembled = nil
            assemblyCount += 1
            var absent = Snapshot.absent(now: now)
            absent.revision = assemblyCount
            return absent
        }
        let rows = outcome.rows
        // The same process-evidence gate as the cached path: the fresh read
        // publishes only what this scan's listing proves is in play.
        let roots = OpenCodeSessionRules.rosterRoots(
            rows,
            now: now,
            openCodeProcessRunning: openCodeProcessRunning,
            processObservationIsAuthoritative: processObservationIsAuthoritative
        )
        // Plan 4's ledger observation is taken from THE FRESH GENERATION ONLY —
        // this branch is the only place the database was actually read, and the
        // fingerprint guard above is what decided the generation is new. It is
        // also taken BEFORE the weekly read, so a weekly failure cannot suppress
        // it, and it is deliberately independent of `roots`: ledger discovery
        // pages the session table by its own stable key rather than by the
        // published roster, so a durable session the display cap hides is still
        // measured.
        let observedAtMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let ledgerSweep = OpenCodeSessionRules.ledgerDayWindow(
            endingAtMs: observedAtMs,
            dayCount: DomainTiming.OpenCode.ledgerWindowDays
        ).map { window in
            OpenCodeLedgerIngestion.sweep(
                databasePath: databasePath,
                fromDayKey: window.fromDayKey,
                throughDayKey: window.throughDayKey,
                observedAtMs: observedAtMs
            )
        }
        let weekly = OpenCodeSessionReader.readWeeklyUsage(
            databasePath: databasePath,
            sessionIDs: roots.map(\.id),
            weekStart: weekStart,
            weekEnd: weekStart.addingTimeInterval(Self.weekLength)
        )
        let cache = ReadCache(
            fingerprint: fingerprint,
            weekStart: weekStart,
            rows: rows,
            weeklyBySession: weekly.mapValues(OpenCodeSessionRules.weekSplit(from:)),
            schemaDegraded: outcome.isSchemaDegraded,
            skippedMalformedRows: outcome.skippedMalformedRows,
            ledgerSweep: ledgerSweep,
            // Read for the WIDEST roster (recency only), not this tick's
            // process-gated one: a cache hit after OpenCode starts can publish
            // roots this read's gate excluded, and they need a reading too.
            latestPromptTokensBySession: OpenCodeSessionReader.readLatestPromptTokens(
                databasePath: databasePath,
                sessionIDs: OpenCodeSessionRules.rosterRoots(rows, now: now).map(\.id)
            ),
            week: OpenCodeWeeklyReader.read(
                databasePath: databasePath,
                weekStart: weekStart,
                weekEnd: weekStart.addingTimeInterval(Self.weekLength)
            )
        )
        lastRead = cache
        return assemble(cache, ledgerSweep: ledgerSweep)
    }

    /// One whole calendar week re-read from the database — the week that just
    /// ended, at rollover, so the archive carries THAT week's facts rather than
    /// the new week's first (empty) scan.
    func readWeek(weekStart: Date) -> OpenCodeWeeklyReader.Week? {
        Self.readWeekFromDisk(weekStart: weekStart, databasePath: databasePath)
    }

    /// The same read for the weekly browser's archived weeks. OpenCode's store
    /// is durable history, so a past week re-derived from it is exact — and it
    /// is how weeks archived before s127 (tokens 0, no projects, no tools) show
    /// their real usage without rewriting the archive files.
    nonisolated static func readWeekFromDisk(
        weekStart: Date,
        databasePath: String? = nil
    ) -> OpenCodeWeeklyReader.Week? {
        let path = databasePath ?? SourceRegistry.current.primary(.opencode).root.appendingPathComponent("opencode.db").path
        return OpenCodeWeeklyReader.read(
            databasePath: path,
            weekStart: weekStart,
            weekEnd: weekStart.addingTimeInterval(7 * 24 * 60 * 60)
        )
    }

    @MainActor
    static func materialize(
        _ snapshot: Snapshot,
        now: Date
    ) -> [ClaudeSession] {
        snapshot.roots.compactMap { row in
            makeSession(
                row: row,
                children: snapshot.childrenByParent[row.id] ?? [],
                snapshot: snapshot,
                now: now
            )
        }
    }

    private static func contextUsage(used: Int?, limit: Int?, model: String?) -> TokenUsage? {
        guard let used, used > 0, let limit, let model, !model.isEmpty else { return nil }
        return TokenUsage(
            inputTokens: 0,
            cacheCreationInputTokens: 0,
            cacheReadInputTokens: 0,
            outputTokens: 0,
            model: model,
            contextWindowUsedOverride: used,
            contextWindowLimitOverride: limit
        )
    }

    @MainActor
    private static func makeSession(
        row: OpenCodeSessionReader.Row,
        children: [OpenCodeSessionReader.Row],
        snapshot: Snapshot,
        now: Date
    ) -> ClaudeSession? {
        // A row whose persisted counters are implausible is dropped rather than
        // published with a fabricated total (`rosterRoots` already filters, this
        // is the same guard at the mapping site). The LIFETIME total comes from
        // the session table and stays the session's lifetime total.
        guard let totalTokens = row.totalTokens else { return nil }

        let liveness = OpenCodeSessionRules.liveness(
            row: row,
            now: now,
            openCodeProcessRunning: snapshot.openCodeProcessRunning,
            processObservationIsAuthoritative: snapshot.processObservationIsAuthoritative
        )
        // The week comes from the message rows, never from the lifetime
        // counters: a session started three weeks ago but used today must count
        // today, and a session started on Monday must not dump its whole life
        // into week 1.
        let weekSplit = snapshot.weeklyBySession[row.id] ?? .unavailable
        let week = weekSplit.totals
        let model = row.model
        var session = ClaudeSession(
            id: row.id,
            pid: 0,
            cwd: row.directory,
            startedAt: row.createdAt,
            provider: .opencode,
            displayNameOverride: OpenCodeSessionRules.displayName(title: row.title, directory: row.directory),
            // The latest finished call's prompt against the model's declared
            // limit (`OpenCodeContextRules`); no limit, no bar.
            usage: contextUsage(
                used: snapshot.latestPromptTokensBySession[row.id],
                limit: snapshot.contextLimitBySession[row.id],
                model: model
            ),
            activeTime: 0,
            currentTaskStart: nil,
            currentTaskIsActive: false,
            hasPendingToolCall: false,
            activeTools: [],
            totalTokensConsumed: totalTokens,
            estimatedCostUSD: row.cost,
            weeklyTokensConsumed: week.tokens,
            weeklyActiveTime: 0,
            weeklyCostUSD: week.costUSD,
            weeklyCacheCreation: week.cacheWriteTokens,
            weeklyCacheRead: week.cacheReadTokens,
            weeklyInputTokens: week.inputTokens,
            weeklyToolCounts: [:],
            weeklyCompactionCount: 0,
            weeklySubagentsSpawned: children.count,
            totalCacheCreation: row.cacheWriteTokens,
            totalCacheRead: row.cacheReadTokens,
            totalInputTokens: row.inputTokens,
            cacheVelocity: 0,
            hookBlockCount: 0,
            hookBlocks: [],
            // Honest liveness: alive only when an `opencode` process was
            // OBSERVED and this row's recorded activity is recent. Every other
            // unarchived row exports the non-live status instead of `available`.
            isAlive: liveness == .live,
            turns: [],
            subagents: children.map { subagent(for: $0, now: now) },
            toolCounts: [:],
            compactionCount: 0,
            contextVelocity: 0,
            longestTaskDuration: nil,
            jsonlLastModifiedAt: row.updatedAt,
            jsonlFileAge: max(0, now.timeIntervalSince(row.updatedAt))
        )
        session.runtimeModel = model
        session.runtimeProvider = row.backendProvider
        session.sessionSource = row.agent
        session.reasoningTokens = row.reasoningTokens
        // `.unobserved` is its own answer: the process listing could not be
        // read, so the row exports `unknown` (grey, "telemetry unavailable")
        // rather than a confident `dead`. This is the s115 shape of failure —
        // a local observation that fails closed must be VISIBLE, not silently
        // reported as death.
        session.hasAuthoritativeOperationalStatus = liveness != .unobserved
        session.hasAuthoritativeUsageTelemetry = true
        session.hasAuthoritativeWeeklyTelemetry = weekSplit.isExact
        session.hasAuthoritativeAvailabilityTimestamp = liveness != .unobserved
        session.hasAuthoritativeTimeline = true
        session.lastEntryDate = row.updatedAt
        session.sourceObservedAt = now
        switch liveness {
        case .unobserved:
            session.activityDetail =
                "OpenCode rows are unverified on this scan: the local process listing could not be read, so no session can be confirmed running."
        default:
            session.activityDetail = row.agent.map { "OpenCode agent: \($0)" }
        }
        return session
    }

    /// An OpenCode child session (`parent_id`) as a subagent row. The database
    /// holds no completion flag, so recency stands in for one: a child that has
    /// not written inside `liveActivityWindow` is finished and exports `dead`
    /// (Blob World drops it); a recent one renders `available` via
    /// `ExternalStateRules.childStatus`. Before s125 `didComplete` was always
    /// false, so every finished subtask (up to the display cap) slept beside
    /// its parent forever.
    @MainActor
    private static func subagent(for child: OpenCodeSessionReader.Row, now: Date) -> SubagentInfo {
        SubagentInfo(
            id: child.id,
            displayName: OpenCodeSessionRules.displayName(title: child.title, directory: child.directory),
            description: description(for: child),
            subagentType: OpenCodeSessionRules.subagentType,
            model: child.model ?? "",
            tokenCount: child.totalTokens ?? 0,
            estimatedCostUSD: child.cost,
            isActive: false,
            activeTools: [],
            startDate: child.createdAt,
            lastActiveDate: child.updatedAt,
            didComplete: now.timeIntervalSince(child.updatedAt) > DomainTiming.OpenCode.liveActivityWindow
        )
    }

    @MainActor
    private static func description(for child: OpenCodeSessionReader.Row) -> String {
        var parts: [String] = []
        if let tokens = child.totalTokens, tokens > 0 {
            parts.append("\(formattedTokens(tokens)) tokens")
        }
        if child.cost > 0.01 {
            // The amount OpenCode reports is the PROVIDER'S own report, so it is
            // labelled accordingly: an estimate label would claim a Visualizer
            // calculation this lane never made, and a bare "$" would claim a
            // charge it cannot prove.
            parts.append(String(format: "$%.2f %@", child.cost, OpenCodeSessionRules.Money.sessionSuffix))
        }
        if parts.isEmpty { parts.append("idle") }
        return parts.joined(separator: ", ")
    }

    @MainActor
    private static func formattedTokens(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }
}

/// Reads the kernel's process table once for this lane, mirroring
/// `HermesProviderScanService.runningGatewayProfiles`: the same `/bin/ps` call,
/// the same fail-closed parse, and the same deliberately generous entry bound
/// (a bound below the kernel's own process ceiling turns a busy Mac into a
/// silent kill switch — see `DomainTiming.OpenCode.processListEntryLimit`).
///
/// `-o comm=` is the kernel's own view of the executable image. Free-form
/// command text is deliberately not consulted: a shell command that merely
/// mentions `opencode` is not evidence that OpenCode is running.
enum OpenCodeProcessReader {
    nonisolated static func runningProcesses(processTable: [ProcessTableEntry]?) -> [OpenCodeProcessObservation]? {
        guard let table = processTable,
              let pids = ProcessTableRules.bounded(
                  ProcessTableRules.pids(ownedBy: UInt32(getuid()), in: table),
                  maximumCount: DomainTiming.OpenCode.processListEntryLimit) else { return nil }
        var result: [OpenCodeProcessObservation] = []
        for pid in pids {
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(Int32(pid), &path, UInt32(path.count)) > 0 else {
                // An unrelated process exiting must not invalidate OpenCode,
                // but a supported OpenCode executable whose path cannot be read
                // is unknown evidence, not verified absence: every supported
                // name (`opencode`, version- and platform-stamped) counts, as
                // the kernel's 16-byte `p_comm` may carry only its start.
                if let name = table.first(where: { $0.pid == pid })?.name,
                   OpenCodeSessionRules.isOpenCodeExecutable(name) { return nil }
                continue
            }
            result.append(OpenCodeProcessObservation(pid: pid, executablePath: String(cString: path)))
        }
        return result
    }
}
