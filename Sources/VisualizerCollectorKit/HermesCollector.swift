import ClaudeVisualizerCore
import Foundation

/// Hermes on Linux: every profile's `state.db`, read-only, through the Core
/// Hermes rules (`HermesSessionRules`, `HermesConversationRules`,
/// `HermesRouteRules`), into rows of the P1 `CollectorState` contract.
///
/// It follows the Mac's `HermesProviderScanService` read, with the Mac-only
/// parts replaced and nothing guessed:
/// - Profiles: every directory under `<root>/profiles`, plus `default` (the
///   root itself) when the root has its own `state.db`.
/// - A running gateway is proved by the profile's `gateway.lock` naming a
///   process the `ProcessTable` still shows with the same start time and a
///   Python executable. (The Mac also reads gateway command lines; the
///   collector reads no command lines, so a gateway that wrote no lock is
///   not seen as running. Its routed chats then read as offline.)
///   The start time is compared in the unit Hermes writes on Linux: the
///   lock's `start_time` (and a background command's `host_start_time`) is
///   `/proc/<pid>/stat` field 22, clock ticks since boot, where the Mac's
///   Hermes writes epoch hundredths. The process's start (boot time plus
///   ticks, as the `/proc` table reports it) is turned back into ticks since
///   boot before it is compared, with the same tolerances as the Mac. With
///   no boot time to measure against, nothing is proved live.
/// - Sessions: the same metadata, ancestor, descendant, turn-lease and detail
///   passes, in process (`CollectorSQLite`) instead of `/usr/bin/sqlite3`.
/// - Model and backend: a row's model and backend come from what the session
///   itself recorded (the served route, else the session's own columns). A
///   configured default is not what a session ran on, so a session that
///   recorded none has no model or backend at all.
/// - Context (#143), as the Mac reads it, through the same Core rules:
///   - used: the gateway's `last_prompt_tokens`, else the exact prompt of
///     the latest call recovered from a single-call step in the session's
///     cumulative counters (`PromptCounterSample.filling`). The samples are
///     kept between passes in memory only: after a collector restart a
///     session that makes no call has no reading until its next single-call
///     step (the Mac also keeps them in a file).
///   - limit: the profile's `config.yaml` (`HermesProfileConfig`, its
///     `model.context_length` and per-model declarations) through
///     `HermesSessionRules.sessionContextWindowLimit`, the same rule the Mac
///     uses; with a reading, a model the pricing catalogue knows gives its
///     catalogued window. Otherwise absent: no generic fallback window.
///   - fraction: used / limit, only when both are known.
///   A `config.yaml` that cannot be read completely counts as no config.
/// - Not kept: no weekly figures (`tokens.weekly`, `costs.weeklyUSD`): those
///   are P5's ledger.
///
/// The tool is `hermes`; `backendProvider` is the model's backend and is
/// never the tool or derived from the model. Unknown values are absent.
public struct HermesCollector: SessionCollector {
    public let provider = "hermes"
    /// Hermes' home folder (see `defaultRoot`).
    public let root: URL
    /// The machine part of the Hermes presentation ids, as the Mac passes its
    /// own (`HermesConversationRules.presentationID`).
    public let machineID: String
    /// When the machine booted and how long a clock tick is, to read the start
    /// ticks Hermes records. Nil when it cannot be read.
    public let bootReference: @Sendable () -> BootReference?
    /// Each profile's prompt-counter samples from the previous pass (#143).
    /// Shared by copies of this collector, so the daemon's one reader keeps
    /// them across passes.
    let promptSamples = PromptSampleStore()

    public init(root: URL, machineID: String,
                bootReference: @escaping @Sendable () -> BootReference? = HermesCollector.systemBootReference) {
        self.root = root
        self.machineID = machineID
        self.bootReference = bootReference
    }

    /// Profile → session → the last prompt-counter sample, kept between
    /// passes in memory only. A pass replaces it as a whole when it finishes,
    /// so a pass that throws leaves the previous samples untouched.
    final class PromptSampleStore: @unchecked Sendable {
        private let lock = NSLock()
        private var byProfile: [String: [String: HermesSessionRules.PromptCounterSample]] = [:]

        var samples: [String: [String: HermesSessionRules.PromptCounterSample]] {
            lock.lock(); defer { lock.unlock() }
            return byProfile
        }

        func replace(with samples: [String: [String: HermesSessionRules.PromptCounterSample]]) {
            lock.lock(); defer { lock.unlock() }
            byProfile = samples
        }
    }

    /// What a start time in clock ticks since boot is measured against.
    public struct BootReference: Equatable, Sendable {
        /// `btime` of `/proc/stat`: the same boot time the `/proc` process
        /// table adds the ticks to.
        public let bootTime: Date
        /// `sysconf(_SC_CLK_TCK)`, 100 on Linux.
        public let ticksPerSecond: Double

        public init(bootTime: Date, ticksPerSecond: Double) {
            self.bootTime = bootTime
            self.ticksPerSecond = ticksPerSecond
        }

        /// A process's start, as clock ticks since boot.
        func ticks(startedAt: Date) -> Double {
            startedAt.timeIntervalSince(bootTime) * ticksPerSecond
        }
    }

    public static let systemBootReference: @Sendable () -> BootReference? = {
        guard let data = FileManager.default.contents(atPath: "/proc/stat"),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let ticks = Double(sysconf(Int32(_SC_CLK_TCK)))
        for line in text.split(separator: "\n") where line.hasPrefix("btime ") {
            guard let seconds = Double(line.dropFirst("btime ".count).trimmingCharacters(in: .whitespaces)),
                  seconds > 0, ticks > 0 else { return nil }
            return BootReference(bootTime: Date(timeIntervalSince1970: seconds), ticksPerSecond: ticks)
        }
        return nil
    }

    /// Hermes' home as the Mac resolves it (`SourceRegistry`): `HERMES_HOME`
    /// when it is an absolute path, else the conventional folder in the home
    /// directory.
    public static func defaultRoot(environment: [String: String] = ProcessInfo.processInfo.environment,
                                   home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        SourceRegistry(environment: environment, homeURL: home, health: { _ in .found },
                       profileNames: { _ in [] }, fileExists: { _ in false })
            .primary(SourceRegistry.Kind(rawValue: "hermes")!).root
    }

    /// Why a pass could not be read. Carries no path or database text.
    public enum ReadError: Error, Equatable {
        /// `<root>/profiles` exists but cannot be listed.
        case profilesUnreadable
        /// A tracked profile's `state.db` exists but could not be read
        /// safely; the whole pass is unknown rather than missing its rows.
        case profileUnreadable
    }

    public func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        let profiles = try profileDescriptors()
        // The collector itself is always in the table: an empty read means the
        // table could not be read, so no row can be confirmed live or closed.
        let authoritative = !processes.processes().isEmpty
        let liveLocks = authoritative ? lockedGatewayProfiles(profiles, processes: processes) : [:]
        let running = Set(liveLocks.keys)
        var gatewayProbe: HermesGatewayOwner.Probe?
        let roster = Set(HermesSessionRules.rosterProfileNames(
            discovered: profiles.map {
                HermesSessionRules.DiscoveredProfile(name: $0.name, stateDatabaseModifiedAt: modifiedAt($0.database))
            },
            runningProfiles: running,
            now: now
        ))
        let background = authoritative ? liveBackgroundProcesses(profiles, processes: processes) : []
        // The shared gateway's routing index (root `state.db`), read once. Nil
        // when absent or unreadable: then each profile's own table is used.
        let rootDatabase = root.appendingPathComponent("state.db")
        let sharedRouted: [String: Set<String>]? = FileManager.default.fileExists(atPath: rootDatabase.path)
            ? CollectorSQLite.read(databaseURL: rootDatabase) { $0.json(HermesSessionRules.sharedRoutedSessionsQuery) }
                .flatMap(HermesSessionRules.sharedRoutedSessionIDs(fromSQLiteJSON:))
            : nil

        // Samples of every discovered profile carry over; a profile that is
        // not read this pass keeps its last ones, as on the Mac, whose
        // samples only move when the profile's database changes.
        let discovered = Set(profiles.map(\.name))
        var samples = promptSamples.samples.filter { discovered.contains($0.key) }
        var sessions: [CollectorSession] = []
        for profile in profiles where roster.contains(profile.name) {
            // A running gateway with no database yet has no conversation.
            guard FileManager.default.fileExists(atPath: profile.database.path) else { continue }
            let admissionSource = liveLocks[profile.name].flatMap { _ in HermesGatewayAdmissions.Source(database: profile.database) }
            guard let read = CollectorSQLite.read(databaseURL: profile.database, { connection in
                HermesStateDatabase.records(connection, profileName: profile.name).map { records in
                    let candidates = admissionSource == nil ? [] :
                        HermesGatewayAdmissions.candidates(for: records, query: { connection.json($0) }) ?? []
                    return (records, HermesStateDatabase.legacyRoutedSessionIDs(connection), candidates)
                }
            }) else { throw ReadError.profileUnreadable }
            let (unfilled, legacyRouted, candidates) = read
            let filled = HermesSessionRules.PromptCounterSample.filling(unfilled, previous: samples[profile.name] ?? [:])
            samples[profile.name] = filled.samples
            var records = filled.records
            if !candidates.isEmpty, let admissionSource, let lock = liveLocks[profile.name] {
                if gatewayProbe == nil { gatewayProbe = HermesGatewayOwner.Probe(root: root) }
                let owner = gatewayProbe?.owner(of: lock.value, profileHome: profile.home)
                if let owner {
                    let current = admissionSource.revalidate(candidates) {
                        CollectorSQLite.read(databaseURL: profile.database) { connection in
                            HermesGatewayAdmissions.candidates(for: unfilled, query: { connection.json($0) })
                        }
                    }
                    if SourceFileStamp.fileGeneration(profile.home.appendingPathComponent("gateway.lock")) == lock.stamp {
                        let owned = HermesGatewayAdmissions.owned(current, by: owner, profileHome: profile.home)
                        records = HermesGatewayAdmissions.filling(records, owned: owned)
                    }
                }
            }
            let config = profileConfig(profile)
            let resolved = HermesContextLengthCache.read(profileDirectory: profile.home)
            let routed = HermesSessionRules.effectiveRoutedSessionIDs(
                profileName: profile.name, shared: sharedRouted, legacy: { legacyRouted })
            let rows = HermesSessionRules.profileRows(
                profileName: profile.name,
                gatewayRunning: running.contains(profile.name),
                sessions: records,
                now: now,
                trackedProfiles: roster,
                routedSessionIDs: routed
            )
            sessions += rows.compactMap { row in
                HermesRowMapping.session(row: row, profileName: profile.name, records: records, config: config,
                                         resolved: resolved, authoritative: authoritative, background: background,
                                         machineID: machineID, now: now)
            }
        }
        promptSamples.replace(with: samples)
        return CollectorReading(sessions: sessions)
    }

    /// The largest `config.yaml` read. Hermes' own is tens of KiB.
    static let maximumConfigBytes = 1024 * 1024

    /// The profile's `config.yaml` through the parse the Mac uses, or nil
    /// when it is absent, not a regular file, too large or not complete.
    func profileConfig(_ profile: Profile) -> HermesProfileConfig? {
        let url = profile.home.appendingPathComponent("config.yaml")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue ?? .max <= Self.maximumConfigBytes,
              let data = FileManager.default.contents(atPath: url.path),
              data.count <= Self.maximumConfigBytes,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return HermesProfileConfig.parse(text)
    }

    // MARK: - Discovery

    struct Profile {
        let name: String
        /// The profile's Hermes home (`<root>` for `default`).
        let home: URL
        var database: URL { home.appendingPathComponent("state.db") }
    }

    func profileDescriptors() throws -> [Profile] {
        let manager = FileManager.default
        let directory = root.appendingPathComponent("profiles", isDirectory: true)
        var names: [String] = []
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue {
            guard let entries = try? manager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { throw ReadError.profilesUnreadable }
            names = entries
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .map(\.lastPathComponent)
                .filter { !$0.isEmpty && $0 != "default" }
        }
        // `default` is not a folder under `profiles/`: it is the root itself,
        // and exists only where the root carries its own database.
        if manager.fileExists(atPath: root.appendingPathComponent("state.db").path) {
            names.append("default")
        }
        return Set(names).sorted().map { name in
            Profile(name: name, home: name == "default" ? root : directory.appendingPathComponent(name, isDirectory: true))
        }
    }

    private func modifiedAt(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    private struct LiveGatewayLock {
        let value: HermesSessionRules.GatewayLock
        let stamp: String
    }

    /// Profiles whose `gateway.lock` names a live gateway process.
    private func lockedGatewayProfiles(_ profiles: [Profile], processes: ProcessTable) -> [String: LiveGatewayLock] {
        var result: [String: LiveGatewayLock] = [:]
        // Nothing can be proved live without a boot time to measure ticks from.
        guard let boot = bootReference() else { return result }
        for profile in profiles {
            let lockURL = profile.home.appendingPathComponent("gateway.lock")
            guard let stamp = SourceFileStamp.fileGeneration(lockURL), stamp != "missing",
                  let attributes = try? FileManager.default.attributesOfItem(atPath: lockURL.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? .max <= 64 * 1024,
                  let data = FileManager.default.contents(atPath: lockURL.path),
                  let lock = HermesSessionRules.parseGatewayLock(data),
                  SourceFileStamp.fileGeneration(lockURL) == stamp else { continue }
            let process = processes.process(pid: Int32(clamping: lock.pid))
            // The Core rule compares `lock.startedAt` (the recorded number
            // / 100) with the process's start; here that number is clock
            // ticks since boot, so the process's start is put in the same
            // unit: its ticks since boot / 100. The one-second tolerance and
            // the executable and home checks are the Core's, unchanged.
            let comparable = process?.startedAt.map { boot.ticks(startedAt: $0) / 100 }
            if HermesSessionRules.gatewayLockIsLive(
                lock, profileHome: profile.home.path,
                processStartedAt: comparable,
                processExecutablePath: process?.executablePath) {
                result[profile.name] = LiveGatewayLock(value: lock, stamp: stamp)
            }
        }
        return result
    }

    /// Hermes' live background commands (`processes.json`, root and every
    /// profile), kept only while the process table still shows the same
    /// process Hermes started.
    func liveBackgroundProcesses(_ profiles: [Profile], processes: ProcessTable) -> [HermesBackgroundProcessRules.Entry] {
        let files = ([root] + profiles.map(\.home)).compactMap { home -> [HermesBackgroundProcessRules.Entry]? in
            let url = home.appendingPathComponent("processes.json")
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? .max <= 1024 * 1024,
                  let data = FileManager.default.contents(atPath: url.path) else { return nil }
            return HermesBackgroundProcessRules.decode(data)
        }
        // `host_start_time` is clock ticks since boot on Linux (see the type's
        // comment), so the live process's start is put in ticks since boot.
        // Without a boot time no entry can be confirmed.
        let boot = bootReference()
        return HermesBackgroundProcessRules.merged(files).filter { entry in
            guard entry.pid > 0, entry.pid <= Int(Int32.max) else { return false }
            let started = processes.process(pid: Int32(entry.pid))?.startedAt
            let live = started.flatMap { started in boot.map { Int64($0.ticks(startedAt: started).rounded()) } }
            return HermesBackgroundProcessRules.isSameProcess(entry: entry, liveStartCentiseconds: live)
        }
    }
}

// MARK: - Row mapping (the Mac's `makeSession` + `exportSession`, as data)

enum HermesRowMapping {
    static func session(
        row: HermesSessionRules.ProfileRow,
        profileName: String,
        records: [HermesSessionRules.SessionRecord],
        config: HermesProfileConfig? = nil,
        resolved: HermesContextLengthCache = .empty,
        authoritative: Bool,
        background: [HermesBackgroundProcessRules.Entry],
        machineID: String,
        now: Date
    ) -> CollectorSession? {
        guard let sessionID = row.sessionID else { return nil }
        let selected = records.first { $0.id == sessionID }
        let scoped = HermesSessionRules.conversationRecords(selectedSessionID: sessionID, sessions: records)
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
              let totalTokens = HermesSessionRules.canonicalTokenTotal(
                  input: input, outputIncludingReasoning: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
        else { return nil }

        // The route that answered the latest call; `sessions`' own billing
        // columns keep the FIRST accounted route and are the last resort.
        let served = selected?.servedRoute
        let model = nonBlank(served?.model ?? row.model)
        let backend = nonBlank(served?.provider ?? row.billingProvider)
        let route = served?.label ?? HermesRouteRules.label(
            provider: row.billingProvider, baseURL: row.billingBaseURL, billingMode: row.billingMode)
        // The Mac's window for this session (#143): the profile's declared
        // length, resolved for the model actually answering when Hermes is on
        // a fallback. A session with no recorded model has no window.
        let onFallback = HermesFallbackRules.verdict(
            served: served, gatewayRuntime: selected?.gatewayRuntime,
            primary: config?.primaryRoute, chain: config?.routing.fallbackChain ?? [])?.onFallback == true
        let limitHint = model == nil ? nil : HermesSessionRules.sessionContextWindowLimit(
            model: model, provider: backend,
            baseURL: served?.baseURL ?? row.billingBaseURL ?? config?.routing.primaryBaseURL,
            onFallback: onFallback,
            declared: config?.modelContextLengths ?? [:], profileModel: config?.model,
            profileContextLimit: config?.contextWindowLimit, resolved: resolved)

        let isWorking = authoritative && row.status == .working
        let isAlive = authoritative && (row.status == .working || row.status == .idle)
        let status = ExternalStateRules.rosterStatus(isAlive: isAlive, isAuthoritative: authoritative,
                                                     isWorking: isWorking)
        let children = childSessions(parentSessionID: sessionID, records: records, config: config,
                                     resolved: resolved, allowActive: authoritative, now: now)
        let activeChildren = children.filter { $0.status == "working" }.count
        let owners = Set(scoped.map(\.id)).union([sessionID])
        let backgroundCount = isAlive ? HermesBackgroundProcessRules.tasks(for: owners, entries: background).count : 0

        let showsLiveContext = HermesRosterRules.carriesLiveContext(isWorking: isWorking, endedAt: row.endedAt)
        let contextUsed = row.contextWindowUsed.flatMap { used in
            used > 0 && model != nil && showsLiveContext ? used : nil
        }
        let context = HermesContextExport.root(used: contextUsed, limitHint: limitHint, model: model)
        let hasTimeline = HermesSessionRules.authoritativeTimelineDate(for: row) != nil
        let lastEntry = row.lastActivityAt ?? row.endedAt ?? row.startedAt

        return CollectorSession(
            id: HermesConversationRules.presentationID(machineID: machineID, profileName: profileName,
                                                       rootID: row.logicalRootID, segmentID: sessionID),
            provider: "hermes",
            displayName: row.displayName,
            role: "session",
            status: status,
            operationalState: ExternalStateRules.operationalState(
                rosterStatus: status, activeChildAgentCount: activeChildren, backgroundTaskCount: backgroundCount),
            model: model,
            backendProvider: backend,
            route: route,
            contextUsed: context.used,
            contextLimit: context.limit,
            contextFraction: context.fraction,
            tokens: CollectorTokens(total: totalTokens),
            costs: reportedCost(selected?.estimatedCostUSD).map { CollectorCosts(totalUSD: $0) },
            timestamps: CollectorTimestamps(
                startedAt: hasTimeline ? row.startedAt : nil,
                lastActiveAt: hasTimeline ? lastEntry : nil,
                currentTaskStartedAt: HermesSessionRules.activeWorkStart(
                    mainWorking: isWorking, mainTurnStartedAt: selected?.turnStartedAt, activeChildStarts: []),
                endedAt: hasTimeline ? row.endedAt : nil,
                sourceObservedAt: now
            ),
            hermesConversation: HermesConversationMetadata.make(
                machineID: machineID, profileName: profileName,
                profileLabel: HermesSessionRules.profileDisplayName(profileName),
                kind: .conversation, ordinal: row.displayOrdinal, title: row.title),
            children: children
        )
        // As on the Mac, every open background process is a shell (#42).
        .withBackgroundCounts(shells: backgroundCount, monitors: 0)
    }

    /// The conversation's delegated agents (the Mac's `childSubagents` +
    /// `exportChild`): newest start first, with the Mac's live budget.
    static func childSessions(
        parentSessionID: String,
        records: [HermesSessionRules.SessionRecord],
        config: HermesProfileConfig? = nil,
        resolved: HermesContextLengthCache = .empty,
        allowActive: Bool,
        now: Date
    ) -> [CollectorSession] {
        let spawnOrdered = HermesSessionRules.subagentDescendants(selectedSessionID: parentSessionID, sessions: records)
        let agents: [(start: Date?, row: CollectorSession)] = spawnOrdered.enumerated().compactMap { index, child in
            guard let tokens = HermesSessionRules.canonicalTokenTotal(
                input: child.inputTokens ?? 0, outputIncludingReasoning: child.outputTokens ?? 0,
                cacheRead: child.cacheReadTokens ?? 0, cacheWrite: child.cacheWriteTokens ?? 0) else { return nil }
            let active = allowActive && HermesSessionRules.isWorking(record: child, now: now)
            let didComplete = child.endedAt != nil
            let status = ExternalStateRules.childStatus(isActive: active, didComplete: didComplete, subagentType: "agent")
            let served = child.servedRoute
            let lastActive = active ? now : (child.endedAt ?? child.lastActivityAt ?? child.startedAt)
            // The Mac's `SubagentInfo` context: the child's own reading
            // against its own model's window (#143).
            let context = HermesContextExport.child(
                used: child.contextWindowUsed,
                limit: HermesSessionRules.childContextWindowLimit(
                    model: served?.model ?? child.model, provider: served?.provider ?? child.billingProvider,
                    baseURL: served?.baseURL ?? child.billingBaseURL,
                    declared: config?.modelContextLengths ?? [:], profileModel: config?.model,
                    profileContextLimit: config?.contextWindowLimit, resolved: resolved))
            let row = CollectorSession(
                id: child.id,
                provider: "hermes",
                displayName: "Agent \(index + 1)",
                role: "agent",
                status: status,
                operationalState: status == "dead" ? "dead" : (status == "working" ? "working" : "free"),
                model: nonBlank(served?.model ?? child.model),
                backendProvider: nonBlank(served?.provider ?? child.billingProvider),
                route: served?.label ?? HermesRouteRules.label(
                    provider: child.billingProvider, baseURL: child.billingBaseURL, billingMode: child.billingMode),
                contextUsed: context.used,
                contextLimit: context.limit,
                contextFraction: context.fraction,
                tokens: CollectorTokens(total: tokens),
                costs: reportedCost(child.estimatedCostUSD).map { CollectorCosts(totalUSD: $0) },
                timestamps: CollectorTimestamps(
                    startedAt: child.startedAt,
                    lastActiveAt: lastActive,
                    currentTaskStartedAt: status == "working" ? child.startedAt : nil,
                    endedAt: didComplete ? lastActive : nil
                )
            )
            return (child.startedAt, row)
        }
        let ordered = agents.sorted {
            let l = $0.start ?? .distantPast, r = $1.start ?? .distantPast
            return l == r ? $0.row.id < $1.row.id : l > r
        }.map(\.row)
        // The Mac keeps every finished agent and at most the live budget of
        // running ones (`BlobWorldLiveBudget`).
        let live = Set(BlobWorldLiveBudget.selection(childLive: ordered.map { $0.status != "dead" }, taskLive: []).children)
        return ordered.enumerated().compactMap { index, row in row.status == "dead" || live.contains(index) ? row : nil }
    }

    /// A cost Hermes itself recorded: only a positive, finite amount, rounded
    /// as the Mac rounds it. Empty is not zero, and a zero amount is not a
    /// price (the ledger's `reported` rule), so either is absent.
    static func reportedCost(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return (value * 10_000).rounded() / 10_000
    }

    static func nonBlank(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

/// The three context values of a Hermes row, as the Mac's exporter writes
/// them, minus its display fallbacks (#143). Unknown stays absent.
enum HermesContextExport {
    struct Values: Equatable {
        var used: Int?
        var limit: Int?
        var fraction: Double?
    }

    /// A conversation row. Without a reading the limit is the session's own
    /// window (the Mac's `contextWindowLimitHint`). With one it is that
    /// window, else the window the pricing catalogue lists for the model
    /// (the Mac's `knownContextWindowLimit`). When neither is known the
    /// fraction is absent, as on the Mac (#235: never a generic 200K).
    static func root(used: Int?, limitHint: Int?, model: String?) -> Values {
        let hint = limitHint.flatMap { $0 > 0 ? $0 : nil }
        guard let used, used > 0, let model else { return Values(used: nil, limit: hint, fraction: nil) }
        let limit = ModelPricingRegistry.knownContextWindowLimit(forModel: model, observedLimit: hint)
        return Values(used: used, limit: limit, fraction: limit.flatMap { fraction(used: used, limit: $0) })
    }

    /// A delegated agent: the Mac exports its context only as a whole, when
    /// both the reading and the agent's own window are known.
    static func child(used: Int?, limit: Int?) -> Values {
        guard let used, used > 0, let limit, let value = fraction(used: used, limit: limit) else { return Values() }
        return Values(used: used, limit: limit, fraction: value)
    }

    /// `used / limit`, full at most, rounded as the Mac rounds it.
    static func fraction(used: Int, limit: Int) -> Double? {
        guard limit > 0 else { return nil }
        return TranscriptRowRules.roundedFraction(min(Double(used) / Double(limit), 1))
    }
}
