import ClaudeVisualizerCore
import Foundation

/// Claude Code's live sessions, read from Claude's own files as shipped:
/// `<claude>/sessions/<pid>.json` names each running session; its transcript
/// `<claude>/projects/<cwd-as-dir>/<sessionId>.jsonl` and the agents under
/// `<sessionId>/subagents/` go through the Core parsers the Mac uses
/// (`ConversationParser`, `EffectiveSessionResolver`, `SubagentStatusRules`,
/// `SameCwdGrouping`, `ScannerDecisionRules`).
///
/// #194: T3 Code's own Claude folders (`T3ProviderFolders`) are read the
/// same way after the primary one, found again every
/// `additionalRootsRefreshInterval`, so a new one needs no restart. Each
/// session's transcript is read in the folder its session file is in.
///
/// Liveness comes from the `ProcessTable`, not from `kill(pid, 0)`: a pid is
/// live only while that process exists and did not start after the session
/// did (a reused pid is not the session).
///
/// What it never does: write, lock or touch any Claude file; read
/// credentials; provision a status line or hook. Account limits are available
/// when a configured status line has already saved compatible captures.
///
/// Left out on purpose (Mac-only signals with no Claude file behind them on
/// Linux): hook blocks, the task list, goals, background-task metering and
/// SDK processes that registered no session file.
public final class ClaudeCodeCollector: SessionCollector, @unchecked Sendable {
    public let provider = "claude"

    /// `~/.claude`, or `$CLAUDE_CONFIG_DIR` (the primary folder).
    public let claudeRoot: URL
    /// How often T3 Code's own Claude folders are looked for again.
    public static let additionalRootsRefreshInterval: TimeInterval = SourceRegistryCache.healthRefreshInterval
    /// The time zone of the weekly totals' Monday boundary (the Mac uses the
    /// local one).
    public let timeZone: TimeZone

    /// A live process that started this long after the session it claims
    /// is a reused pid. Generous: `/proc` start times are converted through
    /// the boot time, which drifts with clock adjustments.
    static let pidReuseTolerance: TimeInterval = 5 * 60

    private let lock = NSLock()
    private var weekStart: Date?
    private let transcripts = IncrementalStateCache<IncrementalParserState>()
    private let agents = IncrementalStateCache<SubagentParserState>()
    /// Per transcript, which of its usage was in a model without a price (the
    /// Core states only keep a cost that priced such usage at the registry's
    /// fallback).
    private let transcriptCoverage = IncrementalStateCache<PricingCoverage>()
    private let agentCoverage = IncrementalStateCache<PricingCoverage>()
    private var entrypoints: [String: String] = [:]
    private var entrypointScannedSize: [String: Int] = [:]
    /// Per `sessions/<pid>.json` path, the last complete record read (#137).
    private var lastGoodRecords: [String: Meta] = [:]
    /// #194: finds T3 Code's own Claude folders; the last answer and when.
    private let discoverAdditionalRoots: () -> [URL]
    private var additionalRoots: [URL] = []
    private var additionalRootsFoundAt: Date?
    /// #206: the T3 conversation of each session (`T3ThreadTitles.conversations`).
    private let conversations: ([String: [String]]) -> [String: String]

    private let captureDirectory: URL?
    private let t3Directory: URL?
    private var captureFileIndices: [URL: RateLimitFilePollingIndex] = [:]
    private var capturePoll = ClaudeCapturePoll()
    private var captureClock = ClaudeStatuslineRateLimits.ObservationClock()
    private var capturedLimits: RateLimits?

    /// - Parameter additionalRoots: T3 Code's own Claude folders, asked
    ///   again every `additionalRootsRefreshInterval` (#194). A folder that
    ///   is the primary one, or one listed before, is read once.
    /// - Parameter conversations: the T3 conversation of each session, asked
    ///   only when sessions share a folder (#206).
    public init(claudeRoot: URL, timeZone: TimeZone = .current,
                captureDirectory: URL? = nil, t3Directory: URL? = nil,
                additionalRoots: @escaping () -> [URL] = { [] },
                conversations: @escaping ([String: [String]]) -> [String: String] = { _ in [:] }) {
        self.claudeRoot = claudeRoot.standardizedFileURL
        self.timeZone = timeZone
        self.captureDirectory = captureDirectory
        self.t3Directory = t3Directory
        self.discoverAdditionalRoots = additionalRoots
        self.conversations = conversations
    }

    /// The primary Claude root of `sources` (`SourceRegistry.current` honours
    /// `$CLAUDE_CONFIG_DIR`), then T3 Code's own Claude folders: the one an
    /// inherited `CLAUDE_CONFIG_DIR` names, those found in its provider
    /// folders and those its settings name (#194).
    public convenience init(sources: SourceRegistry, timeZone: TimeZone = .current, captureDirectory: URL? = nil,
                            conversations: @escaping ([String: [String]]) -> [String: String] = { _ in [:] }) {
        let named = sources.t3ClaudeSources.map(\.root)
        let home = sources.homeURL
        self.init(claudeRoot: sources.primary(.claude).root, timeZone: timeZone,
                  captureDirectory: captureDirectory, t3Directory: home.appendingPathComponent(T3ProviderFolders.t3RelativePath),
                  additionalRoots: { named + T3ProviderFolders.claudeFolders(home: home).map(\.root) },
                  conversations: conversations)
    }

    /// The Claude folders read this pass: the primary one first.
    private func roots(now: Date) -> [String] {
        if let foundAt = additionalRootsFoundAt, now >= foundAt,
           now.timeIntervalSince(foundAt) < Self.additionalRootsRefreshInterval {
            // Found recently: no listing this pass.
        } else {
            additionalRoots = T3ProviderFolders.distinct(discoverAdditionalRoots(), excluding: claudeRoot)
            additionalRootsFoundAt = now
        }
        return [claudeRoot.path] + additionalRoots.map(\.path)
    }

    private func readCapturedLimits(roots: [String], now: Date) -> CollectorRateLimits? {
        let fm = FileManager.default
        var files: [String: Date] = [:]
        let directories = Set([claudeRoot, captureDirectory ?? claudeRoot].map(\.standardizedFileURL))
        for directory in directories {
            var index = captureFileIndices[directory] ?? RateLimitFilePollingIndex()
            let modified = TranscriptFiles.attributes(directory.path)?[.modificationDate] as? Date
            let names = index.requiresDirectoryListing(directoryModificationDate: modified, now: now)
                ? Set(((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter {
                    $0.hasPrefix("rate-limits") && $0.hasSuffix(".json")
                }) : nil
            let candidates = index.filesToStat(directoryModificationDate: modified, candidateFileNames: names, now: now)
            var dates: [String: Date] = [:]
            for name in candidates {
                let path = directory.appendingPathComponent(name).path
                if let attributes = TranscriptFiles.attributes(path), attributes[.type] as? FileAttributeType == .typeRegular,
                   let size = attributes[.size] as? Int, size <= 256 * 1024,
                   let date = attributes[.modificationDate] as? Date {
                    dates[name] = date
                }
            }
            index.recordStats(attemptedFileNames: candidates, modificationDates: dates,
                              cutoff: now.addingTimeInterval(-14 * 86400))
            captureFileIndices[directory] = index
            for (name, date) in index.recentModificationDates {
                files[directory.appendingPathComponent(name).path] = date
            }
        }
        let ownership = ClaudeCaptureOwnership(primary: claudeRoot.path, others: Array(roots.dropFirst()),
                                              excludedTrees: t3Directory.map { [$0.path] } ?? [])
        if let counted = capturePoll.countedFilesIfChanged(files, readingsCountFrom: nil, ownership: ownership,
                                                          contents: { fm.contents(atPath: $0) }) {
            capturedLimits = ClaudeStatuslineRateLimits.load(files: counted, clock: &captureClock, now: now)
        }
        guard let capturedLimits else { return nil }
        let source = "Claude Code status line"
        return CollectorRateLimits(
            fiveHour: capturedLimits.fiveHour.map { CollectorRateWindow($0, source: source, now: now) },
            weekly: capturedLimits.sevenDay.map { CollectorRateWindow($0, source: source, now: now) },
            fableWeekly: capturedLimits.fableWeekly.map { CollectorRateWindow($0, source: source, now: now) },
            weeklySource: source, weeklyFetchedAt: capturedLimits.sevenDay?.observedAt)
    }

    private func projectDir(cwd: String, root: String) -> String {
        "\(root)/projects/\(PathFormatting.claudeProjectDirName(from: cwd))"
    }

    private func transcriptPath(cwd: String, sessionId: String, root: String) -> String {
        "\(projectDir(cwd: cwd, root: root))/\(sessionId).jsonl"
    }

    public func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        lock.lock()
        defer { lock.unlock() }
        let week = WeeklyCalendar.mondayWeekStart(containing: now, timeZone: timeZone)
        if weekStart != week {
            transcripts.removeAll()
            agents.removeAll()
            transcriptCoverage.removeAll()
            agentCoverage.removeAll()
            weekStart = week
        }
        defer {
            transcripts.endPass()
            agents.endPass()
            transcriptCoverage.endPass()
            agentCoverage.endPass()
        }
        let claudeRoots = roots(now: now)
        let limits = readCapturedLimits(roots: claudeRoots, now: now)
        var listed: [(root: String, name: String)] = []
        for (index, root) in claudeRoots.enumerated() {
            let sessionsDir = "\(root)/sessions"
            let files: [String]?
            if index == 0 {
                // The primary folder: one that cannot be read leaves the tool
                // unread this pass (throws), as before.
                files = try TranscriptFiles.optionalListing(sessionsDir)
                if files == nil && claudeRoots.count == 1 { return CollectorReading(sessions: [], rateLimits: limits) }
            } else {
                // A T3 Code folder that cannot be read is left out on its own.
                files = try? TranscriptFiles.optionalListing(sessionsDir)
            }
            for name in (files ?? []).filter({ $0.hasSuffix(".json") }).sorted() {
                listed.append((root, name))
            }
        }
        let listedPaths = Set(listed.map { "\($0.root)/sessions/\($0.name)" })
        lastGoodRecords = lastGoodRecords.filter { listedPaths.contains($0.key) }
        let metas = listed.compactMap { entry in
            liveMeta(named: entry.name, root: entry.root, processes: processes)
        }
        let registered = Set(metas.map(\.sessionId))
        var byId: [String: (session: ClaudeRow, isDirectMatch: Bool)] = [:]
        var sdkSessions: [ClaudeRow] = []
        for meta in metas {
            let effective = resolveEffectiveMeta(meta, registeredOthers: registered.subtracting([meta.sessionId]), now: now)
            let row = try readSession(meta: meta, effective: effective, weekStart: week, now: now)
            if row.isSdkTemporary {
                sdkSessions.append(row)
                continue
            }
            let isDirectMatch = meta.sessionId == effective.sessionId
            if let existing = byId[row.id] {
                let replace = ScannerDecisionRules.shouldReplaceSessionCandidate(
                    existing: .init(pid: existing.session.pid, startedAt: existing.session.startedAt,
                                    jsonlLastModifiedAt: existing.session.transcriptModifiedAt,
                                    isDirectMatch: existing.isDirectMatch),
                    candidate: .init(pid: row.pid, startedAt: row.startedAt,
                                     jsonlLastModifiedAt: row.transcriptModifiedAt, isDirectMatch: isDirectMatch))
                if replace { byId[row.id] = (row, isDirectMatch) }
            } else {
                byId[row.id] = (row, isDirectMatch)
            }
        }
        // #15: a session another listed session started as a subprocess is
        // listed under it, never as a root of its own (the Mac's rule).
        let rows = byId.values.map(\.session)
        let subprocessOwners = SubprocessChildRules.owners(rows.map {
            .init(id: $0.id, knownAs: $0.knownAs, parentSessionId: $0.subprocessParentSessionId)
        })
        var roots = groupSameCwd(rows.filter { subprocessOwners[$0.id] == nil }, now: now)
        roots = attachSubprocessChildren(rows.filter { subprocessOwners[$0.id] != nil },
                                         owners: subprocessOwners, to: roots, now: now)
        roots = attachSdkSessions(sdkSessions, to: roots, processes: processes, now: now)
        roots.sort { lhs, rhs in
            let lhsContext = lhs.usage?.contextWindowUsed ?? 0
            let rhsContext = rhs.usage?.contextWindowUsed ?? 0
            if lhsContext != rhsContext { return lhsContext > rhsContext }
            if lhs.displayName != rhs.displayName { return (lhs.displayName ?? "") < (rhs.displayName ?? "") }
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.id < rhs.id
        }
        return CollectorReading(sessions: roots.map { $0.collectorSession(now: now) }, rateLimits: limits)
    }

    // MARK: - Session files

    struct Meta {
        let pid: Int
        let sessionId: String
        let cwd: String
        let startedAt: Date
        let entrypoint: String?
        let status: String?
        let updatedAt: Date?
        /// The Claude folder the session file is in (#194).
        let root: String
    }

    /// One `sessions/<pid>.json`, when it names a live session (the Mac's
    /// pre-pass: missing or malformed files, dead pids and vanished working
    /// directories are skipped). A read that catches Claude Code rewriting
    /// the file (empty or cut off) keeps the last good record while its
    /// process lives (#137, `ClaudeSessionRecordRules`).
    private func liveMeta(named name: String, root: String, processes: ProcessTable) -> Meta? {
        let path = "\(root)/sessions/\(name)"
        let read = ClaudeSessionRecordRules.read(FileManager.default.contents(atPath: path),
                                                 record: { Self.meta(from: $0, root: root) })
        let alive: (Meta) -> Bool = {
            Self.isAlive(pid: Int32($0.pid), sessionStartedAt: $0.startedAt, processes: processes)
        }
        guard let meta = ClaudeSessionRecordRules.usableRecord(read, lastGood: lastGoodRecords[path], isAlive: alive),
              alive(meta),
              ScannerDecisionRules.isClaudeOneShotRun(cwd: meta.cwd, entrypoint: meta.entrypoint)
                || TranscriptFiles.isDirectory(meta.cwd) else {
            lastGoodRecords[path] = nil
            return nil
        }
        if ClaudeSessionRecordRules.isComplete(read) { lastGoodRecords[path] = meta }
        return meta
    }

    private static func meta(from json: [String: Any], root: String) -> Meta? {
        guard let pid = int(json["pid"]), pid > 0, pid <= Int(Int32.max),
              let sessionId = json["sessionId"] as? String, !sessionId.isEmpty,
              !sessionId.contains("/"), sessionId != ".", sessionId != "..",
              let cwd = json["cwd"] as? String, cwd.hasPrefix("/"),
              let startedAtMs = double(json["startedAt"]) else { return nil }
        return Meta(pid: pid, sessionId: sessionId, cwd: cwd,
                    startedAt: Date(timeIntervalSince1970: startedAtMs / 1000),
                    entrypoint: json["entrypoint"] as? String,
                    status: json["status"] as? String,
                    updatedAt: double(json["updatedAt"]).map { Date(timeIntervalSince1970: $0 / 1000) },
                    root: root)
    }

    static func isAlive(pid: Int32, sessionStartedAt: Date, processes: ProcessTable) -> Bool {
        guard let process = processes.process(pid: pid) else { return false }
        guard let processStart = process.startedAt else { return true }
        return processStart.timeIntervalSince(sessionStartedAt) <= pidReuseTolerance
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, !isBoolean(number) {
            let double = number.doubleValue
            guard double.isFinite, double == double.rounded(), abs(double) < 9e15 else { return nil }
            return Int(double)
        }
        return value as? Int
    }

    private static func double(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, !isBoolean(number) {
            let double = number.doubleValue
            return double.isFinite ? double : nil
        }
        return nil
    }

    /// swift-corelibs reads JSON booleans as `NSNumber`s of their own class.
    private static func isBoolean(_ number: NSNumber) -> Bool {
        ObjectIdentifier(type(of: number)) == ObjectIdentifier(type(of: NSNumber(value: true)))
    }

    // MARK: - Transcript rotation (`/clear`, resume)

    /// The Mac's `resolveEffectiveSessionMeta`: the session json can keep the
    /// old id after `/clear`; the newest transcript in the project folder
    /// that no other live session owns may be the one now being written.
    private func resolveEffectiveMeta(_ meta: Meta, registeredOthers: Set<String>, now: Date) -> Meta {
        // A Hermes helper run (#148) never rotates: it writes no transcript of
        // its own, so a recent unowned transcript in its folder is some other
        // (closed) session, and swapping to it would publish that old session,
        // with its old model, as a Claude root. Its registered record decides.
        guard ScannerDecisionRules.runFollowsTranscriptRotation(cwd: meta.cwd, entrypoint: meta.entrypoint) else {
            return meta
        }
        let folder = projectDir(cwd: meta.cwd, root: meta.root)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return meta }
        let candidates: [EffectiveSessionResolver.Candidate] = names.filter { $0.hasSuffix(".jsonl") }.compactMap { name in
            let path = "\(folder)/\(name)"
            guard let modified = TranscriptFiles.modificationDate(path) else { return nil }
            let sessionId = String(name.dropLast(6))
            return .init(sessionId: sessionId, modDate: modified,
                         entrypoint: transcriptEntrypoint(sessionId: sessionId, cwd: meta.cwd, root: meta.root))
        }
        let resolution = EffectiveSessionResolver.resolve(.init(
            parentSessionId: meta.sessionId,
            parentEntrypoint: meta.entrypoint,
            parentModDate: TranscriptFiles.modificationDate(transcriptPath(cwd: meta.cwd, sessionId: meta.sessionId,
                                                                           root: meta.root)),
            candidates: candidates,
            registeredOtherSessionIds: registeredOthers,
            now: now))
        guard case .swapTo(let sessionId) = resolution,
              transcriptBelongsToCwd(sessionId: sessionId, cwd: meta.cwd, root: meta.root) else {
            return meta
        }
        return Meta(pid: meta.pid, sessionId: sessionId, cwd: meta.cwd,
                    startedAt: transcriptStartedAt(sessionId: sessionId, cwd: meta.cwd, root: meta.root) ?? meta.startedAt,
                    entrypoint: candidates.first { $0.sessionId == sessionId }?.entrypoint,
                    status: meta.status, updatedAt: meta.updatedAt, root: meta.root)
    }

    /// The transcript's `entrypoint`, from its first 2 MB (cached as the Mac
    /// does: it never changes within a session).
    private func transcriptEntrypoint(sessionId: String, cwd: String, root: String) -> String? {
        let path = transcriptPath(cwd: cwd, sessionId: sessionId, root: root)
        if let cached = entrypoints[path] { return cached }
        let size = (TranscriptFiles.attributes(path)?[.size] as? NSNumber)?.intValue ?? 0
        if let scanned = entrypointScannedSize[path], size <= scanned { return nil }
        let limit = 2 * 1024 * 1024
        guard let data = TranscriptFiles.head(path, limit: min(size, limit)) else { return nil }
        entrypointScannedSize[path] = size >= limit ? Int.max : size
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let entrypoint = json["entrypoint"] as? String else { continue }
            entrypoints[path] = entrypoint
            return entrypoint
        }
        return nil
    }

    private func transcriptBelongsToCwd(sessionId: String, cwd: String, root: String) -> Bool {
        let path = transcriptPath(cwd: cwd, sessionId: sessionId, root: root)
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let size = (TranscriptFiles.attributes(path)?[.size] as? NSNumber)?.intValue ?? 0
        let window = min(size, 16 * 1024)
        if let head = String(data: handle.readData(ofLength: window), encoding: .utf8),
           ClaudeJSONLMetadata.chunkContainsExactCwd(head, cwd: cwd) { return true }
        guard size > window else { return false }
        handle.seek(toFileOffset: UInt64(size - window))
        guard let tail = String(data: handle.readDataToEndOfFile(), encoding: .utf8) else { return false }
        return ClaudeJSONLMetadata.chunkContainsExactCwd(tail, cwd: cwd)
    }

    private func transcriptStartedAt(sessionId: String, cwd: String, root: String) -> Date? {
        guard let data = TranscriptFiles.head(transcriptPath(cwd: cwd, sessionId: sessionId, root: root), limit: 16 * 1024),
              let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let timestamp = json["timestamp"] as? String else { continue }
            return try? Date(timestamp, strategy: .iso8601)
        }
        return nil
    }

    // MARK: - One session

    private func readSession(meta: Meta, effective: Meta, weekStart: Date, now: Date) throws -> ClaudeRow {
        let path = transcriptPath(cwd: effective.cwd, sessionId: effective.sessionId, root: effective.root)
        // A transcript that is there but cannot be read makes the tool unread
        // this pass (throws); only a missing one is "no transcript yet".
        let size = try TranscriptFiles.readableSize(path)
        let attributes = size == nil ? nil : TranscriptFiles.attributes(path)
        let modified = attributes?[.modificationDate] as? Date
        let entrypoint = effective.entrypoint
            ?? transcriptEntrypoint(sessionId: effective.sessionId, cwd: effective.cwd, root: effective.root)
        let state = transcripts.state(for: path) { IncrementalParserState() }
        let coverage = transcriptCoverage.state(for: path) { PricingCoverage(carriesModel: false) }
        if let size {
            try parse(path, size: size, state: state, coverage: coverage, weekStart: weekStart)
        }
        let stats = ConversationParser.snapshot(from: state, jsonlPath: path, weekStart: weekStart)
        let isWorking = ScannerDecisionRules.claudeSessionIsWorking(
            parserTaskIsActive: stats.currentTaskIsActive,
            processStatus: effective.status,
            sessionJSONUpdatedAt: effective.updatedAt,
            jsonlLastWrittenAt: modified,
            now: now)
        var currentTaskStart = isWorking
            ? (stats.currentTaskStart ?? state.currentTaskStartDate ?? state.realTurnStart
                ?? effective.updatedAt ?? modified ?? effective.startedAt)
            : nil
        let sessionIds = [effective.sessionId, meta.sessionId]
        let subagents = try scanSubagents(cwd: effective.cwd, root: effective.root, sessionIds: sessionIds,
                                          parentState: state, weekStart: weekStart)
        let weeklyAgents = subagents.weekly
        let activeAgents = ScannerDecisionRules.activeChildAgentCount(in: subagents.agents)
        if currentTaskStart == nil, OperationalRules.hasActiveWork(currentTaskIsActive: isWorking,
                                                                   activeChildAgentCount: activeAgents) {
            currentTaskStart = state.currentTaskStartDate ?? state.realTurnStart ?? stats.lastEntryDate
                ?? effective.startedAt
        }
        let backgroundTasks = state.openBackgroundTaskList.map { entry in
            BackgroundTaskInfo(id: entry.id, kind: entry.detail.kind, label: entry.detail.label,
                               description: entry.detail.description, startedAt: entry.detail.startedAt)
        }.filter { BackgroundProcessRules.shouldKeep($0, sessionWorking: isWorking, now: now) }
        return ClaudeRow(
            id: effective.sessionId,
            pid: effective.pid,
            cwd: effective.cwd,
            startedAt: effective.startedAt,
            transcriptWasRead: size != nil,
            transcriptModifiedAt: modified,
            transcriptAge: modified.map { now.timeIntervalSince($0) } ?? .infinity,
            usage: stats.usage,
            isWorking: isWorking,
            hasPendingToolCall: stats.hasPendingToolCall,
            currentTaskStart: currentTaskStart,
            lastEntryDate: stats.lastEntryDate,
            totalTokens: stats.totalTokensConsumed,
            totalCost: stats.estimatedCostUSD,
            weeklyTokens: stats.weeklyTokensConsumed + weeklyAgents.tokens,
            weeklyCost: stats.weeklyCostUSD + weeklyAgents.cost,
            turns: stats.turns.count,
            toolCount: stats.toolCounts.values.reduce(0, +),
            subagents: subagents.agents,
            unpricedAgentIds: subagents.unpricedAgentIds,
            totalCostCovered: !coverage.unpricedTotal,
            weeklyCostCovered: !coverage.unpricedWeekly && !subagents.weeklyUnpriced,
            backgroundTasks: backgroundTasks,
            // #148, #157: the one rule the Mac scanner uses too. A one-shot
            // run (SDK call or Hermes helper run) is never a root of its own:
            // it is attached to the Claude session whose process started it,
            // or not shown at all; a Hermes helper run's work is already its
            // Hermes session's row.
            isSdkTemporary: ScannerDecisionRules.isClaudeOneShotRun(cwd: effective.cwd, entrypoint: entrypoint),
            entrypoint: entrypoint,
            knownAs: [meta.sessionId],
            subprocessParentSessionId: state.subprocessParentSessionId,
            toolTitle: SessionFolderName.toolTitle(state.toolTitle))
    }

    /// The Mac's `scanSubagents`: regular agents under `subagents/`, workflow
    /// agents under `subagents/workflows/<id>/`, and the week's usage of all
    /// of them (it belongs to the parent's weekly totals). A subagent folder
    /// that exists but cannot be read makes the whole tool unread this pass.
    private func scanSubagents(cwd: String, root: String, sessionIds: [String], parentState: IncrementalParserState,
                               weekStart: Date)
        throws -> (agents: [SubagentInfo], weekly: ClaudeUsageTotals, weeklyUnpriced: Bool,
                   unpricedAgentIds: Set<String>) {
        var regular: [SubagentInfo] = []
        var workflow: [SubagentInfo] = []
        var weekly = ClaudeUsageTotals.zero
        // Whether any counted agent's week, or any listed agent's total, held
        // usage in a model without a price.
        var weeklyUnpriced = false
        var unpricedAgentIds = Set<String>()
        var counted = Set<String>()
        var seenSessions = Set<String>()
        for sessionId in sessionIds where seenSessions.insert(sessionId).inserted {
            let sessionDir = "\(projectDir(cwd: cwd, root: root))/\(sessionId)"
            let subagentsDir = "\(sessionDir)/subagents"
            for name in try TranscriptFiles.optionalListing(subagentsDir) ?? []
            where name.hasPrefix("agent-") && name.hasSuffix(".jsonl") {
                let path = "\(subagentsDir)/\(name)"
                let agentId = String(name.dropFirst(6).dropLast(6))
                guard let (state, coverage) = try agentState(path, weekStart: weekStart) else { continue }
                if counted.insert(path).inserted {
                    weekly += state.weeklyUsage
                    weeklyUnpriced = weeklyUnpriced || coverage.unpricedWeekly
                }
                if coverage.unpricedTotal { unpricedAgentIds.insert(agentId) }
                guard var info = ConversationParser.subagentSnapshot(from: state, jsonlPath: path) else { continue }
                let completed = parentState.completedAgentIds.contains(agentId)
                    && SubagentStatusRules.completionIsCurrent(completedAt: parentState.agentCompletionDates[agentId],
                                                               lastWrite: info.lastActiveDate)
                if let described = parentState.resolvedAgentDescriptions[agentId] {
                    info.description = described.description
                    if !described.subagentType.isEmpty { info.subagentType = described.subagentType }
                }
                if completed {
                    info.isActive = false
                    info.didComplete = true
                }
                regular.append(info)
            }
            let workflowsDir = "\(subagentsDir)/workflows"
            for workflowId in try TranscriptFiles.optionalListing(workflowsDir) ?? [] {
                let workflowDir = "\(workflowsDir)/\(workflowId)"
                guard TranscriptFiles.isDirectory(workflowDir) else { continue }
                let names = try TranscriptFiles.optionalListing(workflowDir) ?? []
                // No journal yet is fine; one that is there but unreadable is not.
                let journalPath = "\(workflowDir)/journal.jsonl"
                var journal = ""
                if try TranscriptFiles.readableSize(journalPath) != nil {
                    guard let text = try? String(contentsOfFile: journalPath, encoding: .utf8) else {
                        throw ToolFilesUnreadable()
                    }
                    journal = text
                }
                let completedIds = SubagentStatusRules.workflowCompletedAgentIds(journalLines:
                    journal.split(whereSeparator: \.isNewline).map(String.init))
                let transcripts = names.filter { $0.hasPrefix("agent-") && $0.hasSuffix(".jsonl") }
                for name in transcripts where counted.insert("\(workflowDir)/\(name)").inserted {
                    guard let (state, coverage) = try agentState("\(workflowDir)/\(name)", weekStart: weekStart) else { continue }
                    weekly += state.weeklyUsage
                    weeklyUnpriced = weeklyUnpriced || coverage.unpricedWeekly
                }
                let candidates = transcripts.map { name in
                    (name: name, modified: TranscriptFiles.modificationDate("\(workflowDir)/\(name)") ?? .distantPast)
                }.sorted { lhs, rhs in
                    let lhsLive = !completedIds.contains(String(lhs.name.dropFirst(6).dropLast(6)))
                    let rhsLive = !completedIds.contains(String(rhs.name.dropFirst(6).dropLast(6)))
                    if lhsLive != rhsLive { return lhsLive }
                    if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
                    return lhs.name < rhs.name
                }.prefix(SubagentStatusRules.liveChildSafetyCap + SubagentStatusRules.workflowDisplayCap)
                for candidate in candidates {
                    let path = "\(workflowDir)/\(candidate.name)"
                    let agentId = String(candidate.name.dropFirst(6).dropLast(6))
                    guard let (state, coverage) = try agentState(path, weekStart: weekStart) else { continue }
                    if coverage.unpricedTotal { unpricedAgentIds.insert(agentId) }
                    guard let base = ConversationParser.subagentSnapshot(from: state, jsonlPath: path) else { continue }
                    // Wall-clock age, as `subagentSnapshot` (and the Mac) use.
                    let age = Date().timeIntervalSince(candidate.modified)
                    let didComplete = SubagentStatusRules.didCompleteRegularSubagent(
                        parentResolved: completedIds.contains(agentId), fileAge: age,
                        hasOpenForegroundToolUse: state.hasOpenForegroundToolUse)
                    let isActive = !didComplete
                        && age < SubagentStatusRules.staleFileAge(hasOpenForegroundToolUse: state.hasOpenForegroundToolUse)
                    workflow.append(SubagentInfo(
                        id: agentId, displayName: "", description: base.description, subagentType: "workflow",
                        model: base.model, tokenCount: base.tokenCount, estimatedCostUSD: base.estimatedCostUSD,
                        isActive: isActive, activeTools: base.activeTools, startDate: base.startDate,
                        lastActiveDate: base.lastActiveDate, didComplete: didComplete))
                }
            }
        }
        return (SubagentStatusRules.normalizeRegularSubagents(regular)
                    + SubagentStatusRules.normalizeWorkflowSubagents(workflow), weekly, weeklyUnpriced,
                unpricedAgentIds)
    }

    /// One agent transcript, read through the cache; nil when it is gone,
    /// throws when it is there but cannot be read in full.
    private func agentState(_ path: String, weekStart: Date) throws -> (SubagentParserState, PricingCoverage)? {
        guard let size = try TranscriptFiles.readableSize(path) else { return nil }
        let state = agents.state(for: path) { SubagentParserState() }
        let coverage = agentCoverage.state(for: path) { PricingCoverage(carriesModel: true) }
        if size < state.byteOffset { coverage.reset() }
        ConversationParser.parseSubagentIncremental(from: path, into: state, weekStart: weekStart)
        try TranscriptFiles.requireConsumed(state.byteOffset, of: size)
        try coverage.advance(path: path, to: state.byteOffset, weekStart: weekStart)
        return (state, coverage)
    }

    private func parse(_ path: String, size: Int, state: IncrementalParserState, coverage: PricingCoverage,
                       weekStart: Date) throws {
        if size < state.byteOffset { coverage.reset() }
        ConversationParser.parseIncremental(from: path, into: state, weekStart: weekStart)
        try TranscriptFiles.requireConsumed(state.byteOffset, of: size)
        try coverage.advance(path: path, to: state.byteOffset, weekStart: weekStart)
    }

    // MARK: - Grouping

    /// The Mac's `groupSameCwdSessions`: sessions sharing a working directory
    /// are one root (the oldest) with the others as `process` agents, except
    /// that each T3 conversation is a root of its own (#206).
    private func groupSameCwd(_ rows: [ClaudeRow], now: Date) -> [ClaudeRow] {
        var result: [ClaudeRow] = []
        let byFolder = Dictionary(grouping: rows, by: \.cwd)
        let conversationOf = byFolder.values.contains { $0.count > 1 }
            ? conversations(Dictionary(uniqueKeysWithValues: rows.map { ($0.id, [$0.id] + $0.knownAs) })) : [:]
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let groups = byFolder.values.flatMap { group in
            SameCwdGrouping.conversationGroups(group.map {
                .init(id: $0.id, startedAt: $0.startedAt, conversation: conversationOf[$0.id])
            })
        }
        for group in groups {
            let sorted = group.compactMap { byId[$0] }
            guard var parent = sorted.first else { continue }
            let children = Array(sorted.dropFirst())
            let names = Dictionary(uniqueKeysWithValues: SameCwdGrouping.nameClaudeChildren(
                children.map { .init(id: $0.id, pid: $0.pid, startedAt: $0.startedAt) }).map { ($0.id, $0.displayName) })
            for child in children {
                parent.absorbHeadless(child, kind: .sameFolder, displayName: names[child.id] ?? "Headless agent",
                                      now: now)
            }
            result.append(parent)
        }
        return result
    }

    /// #15: sessions another listed session started as a subprocess
    /// (`SubprocessChildRules.owners`), each listed under the root that
    /// holds its owner (the owner itself, or the root whose same-folder
    /// child it is) as that root's headless children are. A child whose
    /// owner is in no root stays a root (never dropped).
    private func attachSubprocessChildren(_ children: [ClaudeRow], owners: [String: String],
                                          to roots: [ClaudeRow], now: Date) -> [ClaudeRow] {
        guard !children.isEmpty else { return roots }
        var result = roots
        var rootIndex: [String: Int] = [:]
        for (index, root) in roots.enumerated() {
            rootIndex[root.id] = index
            for child in root.processChildren where rootIndex[child.info.id] == nil {
                rootIndex[child.info.id] = index
            }
        }
        var byRoot: [Int: [ClaudeRow]] = [:]
        for child in children {
            guard let owner = owners[child.id], let index = rootIndex[owner] else {
                result.append(child)
                continue
            }
            byRoot[index, default: []].append(child)
        }
        for (index, group) in byRoot {
            let existing = result[index].processChildren.count
            let names = SubprocessChildRules.childNames(
                group.map { (id: $0.id, pid: $0.pid, startedAt: $0.startedAt) }, after: existing)
            for child in group.sorted(by: { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }) {
                result[index].absorbHeadless(child, kind: .subprocess,
                                             displayName: names[child.id] ?? "Headless agent", now: now)
            }
        }
        return result
    }

    /// Live SDK one-shot sessions (`entrypoint: sdk-cli` in a temp folder,
    /// and Hermes helper runs, #148) are not roots: each is attached as a
    /// `process` agent to the session whose process started it (its
    /// parent-pid chain), never to a coincidental newest session. One that no
    /// Claude session started (a Hermes helper run under its Hermes process)
    /// is left out, as the Mac leaves out such an SDK one-shot. The Mac
    /// numbers "SDK agent N" over every one-shot, left-out ones included;
    /// a left-out Hermes helper run takes no number, so runs the Mac does not
    /// count as one-shots never renumber the agents that are shown.
    private func attachSdkSessions(_ sdkSessions: [ClaudeRow], to roots: [ClaudeRow],
                                   processes: ProcessTable, now: Date) -> [ClaudeRow] {
        guard !sdkSessions.isEmpty, !roots.isEmpty else { return roots }
        var result = roots
        var owners: [Int: Int] = [:]
        for (index, root) in roots.enumerated() {
            owners[root.pid] = index
            for child in root.groupedPids { owners[child] = owners[child] ?? index }
        }
        let ordered = sdkSessions.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.id < $1.id
        }
        let numbered = ordered.map { session -> (session: ClaudeRow, owner: Int?) in
            var chain: [Int] = []
            var current = Int32(session.pid)
            for _ in 0..<ScannerDecisionRules.syntheticSdkParentMaxDepth {
                guard let parent = processes.process(pid: current)?.parentPID, parent > 1 else { break }
                chain.append(Int(parent))
                current = parent
            }
            let parentPid = ScannerDecisionRules.syntheticSdkParentPid(
                ppidChain: chain, registeredSessionPids: Set(owners.keys))
            return (session, parentPid.flatMap { owners[$0] })
        }.filter {
            ScannerDecisionRules.oneShotRunTakesAgentNumber(
                hasOwner: $0.owner != nil, cwd: $0.session.cwd, entrypoint: $0.session.entrypoint)
        }
        for (ordinal, entry) in numbered.enumerated() {
            guard let index = entry.owner else { continue }
            let session = entry.session
            result[index].processChildren.append(ClaudeProcessChild(
                info: SubagentInfo(
                    id: session.id, displayName: "SDK agent \(ordinal + 1)", description: "",
                    subagentType: "process", model: session.usage?.model ?? "",
                    tokenCount: session.totalTokens, estimatedCostUSD: session.totalCost, isActive: true,
                    startDate: session.currentTaskStart ?? session.startedAt, lastActiveDate: now,
                    didComplete: false,
                    contextWindowUsed: session.usage?.contextWindowUsed,
                    contextWindowLimit: session.usage?.knownContextWindowLimit),
                usageWasRead: session.transcriptWasRead, costIsCovered: session.totalCostCovered))
        }
        return result
    }
}

/// A same-cwd or SDK child, with whether its own transcript was read and
/// whether its total cost has no unpriced usage in it.
struct ClaudeProcessChild {
    let info: SubagentInfo
    let usageWasRead: Bool
    let costIsCovered: Bool
}

/// Which of a transcript's usage the collector cannot price. The Core parsers
/// price every usage line, an unknown model at the registry's fallback row,
/// and keep only the sum; this re-reads the same bytes (the Core parser's
/// own lines, up to its offset) and notes the lines whose model has no
/// registry row, with the same per-response counting and week rule as Core
/// (`ConversationParser`). Cost sums that contain such a line are not prices.
final class PricingCoverage {
    /// Subagent transcripts carry the model forward from the previous line
    /// (and start unknown); the main transcript reads it per line.
    private let carriesModel: Bool
    private let scan = ConsumedLineScan()
    private var tracker = ClaudeResponseUsage.Tracker()
    private var carriedModel = "unknown"
    private(set) var unpricedTotal = false
    private(set) var unpricedWeekly = false

    init(carriesModel: Bool) { self.carriesModel = carriesModel }

    /// The file was truncated: Core re-parses it from the start.
    func reset() {
        scan.rewind()
        tracker = ClaudeResponseUsage.Tracker()
        carriedModel = "unknown"
        unpricedTotal = false
        unpricedWeekly = false
    }

    func advance(path: String, to target: Int, weekStart: Date) throws {
        if target < scan.offset { reset() }
        try scan.advance(path: path, to: target) { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("\"usage\""),
                  let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["type"] as? String == "assistant",
                  !ClaudeJSONLHeuristics.isSyntheticAssistantEntry(json),
                  let message = json["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let inputTokens = usage["input_tokens"] as? Int else { return }
            let model = message["model"] as? String ?? (carriesModel ? carriedModel : "unknown")
            if carriesModel { carriedModel = model }
            let added = tracker.record(
                responseID: ClaudeResponseUsage.responseIdentity(message: message, entry: json),
                observed: .init(input: Int64(inputTokens),
                                cacheWrite: Int64(usage["cache_creation_input_tokens"] as? Int ?? 0),
                                cacheRead: Int64(usage["cache_read_input_tokens"] as? Int ?? 0),
                                output: Int64(usage["output_tokens"] as? Int ?? 0)))
            guard added.total > 0, !TranscriptRowRules.claudeModelIsPriced(model) else { return }
            unpricedTotal = true
            if let stamp = json["timestamp"] as? String, let date = try? Date(stamp, strategy: .iso8601),
               date >= weekStart { unpricedWeekly = true }
        }
    }
}

/// One Claude session as read this pass (the fields of the Mac's
/// `ClaudeSession` the export uses).
struct ClaudeRow {
    let id: String
    let pid: Int
    let cwd: String
    let startedAt: Date
    let transcriptWasRead: Bool
    let transcriptModifiedAt: Date?
    let transcriptAge: TimeInterval
    let usage: TokenUsage?
    let isWorking: Bool
    let hasPendingToolCall: Bool
    let currentTaskStart: Date?
    var lastEntryDate: Date?
    var totalTokens: Int
    var totalCost: Double
    var weeklyTokens: Int
    var weeklyCost: Double
    let turns: Int
    let toolCount: Int
    let subagents: [SubagentInfo]
    /// Ids of `subagents` whose total holds usage in a model without a price.
    let unpricedAgentIds: Set<String>
    /// No usage in the total (this session's transcript, plus its absorbed
    /// children's) was in a model without a price.
    var totalCostCovered: Bool
    /// The same for the week (which also counts this session's agents).
    var weeklyCostCovered: Bool
    /// Open background shells and monitors this session keeps (filtered
    /// against its own activity), plus those of its headless children
    /// (#25, #42). These affect only the badge.
    var backgroundTasks: [BackgroundTaskInfo]
    var backgroundTaskCount: Int { backgroundTasks.count }
    let isSdkTemporary: Bool
    /// The entrypoint the one-shot rules read (#148, #157).
    let entrypoint: String?
    /// The session id the live record names, when the row follows a newer
    /// transcript (#15: a child's `derived-from` may name either).
    var knownAs: [String] = []
    /// The session that started this one as a subprocess (#15).
    var subprocessParentSessionId: String?
    /// The title Claude Code itself gave the session, as a row shows it
    /// (`SessionFolderName.toolTitle`).
    var toolTitle: String?
    var processChildren: [ClaudeProcessChild] = []
    var groupedPids: [Int] = []

    /// Claude Code's own title for the session, else the folder a person
    /// named, else none (#206), as the Mac words it. T3's title replaces it
    /// (`T3NamedCollector`).
    var displayName: String? {
        toolTitle ?? SessionFolderName.label(forWorkingDirectory: cwd)
    }

    /// The Mac's `mergeSessionMetrics`: a grouped child's usage counts in its
    /// root's totals.
    mutating func absorb(_ child: ClaudeRow) {
        totalTokens += child.totalTokens
        totalCost += child.totalCost
        weeklyTokens += child.weeklyTokens
        weeklyCost += child.weeklyCost
        totalCostCovered = totalCostCovered && child.totalCostCovered
        weeklyCostCovered = weeklyCostCovered && child.weeklyCostCovered
        groupedPids.append(child.pid)
    }

    /// The Mac's headless child: a same-folder session (`groupSameCwd`) or
    /// a subprocess child (#15), as a `process` agent whose usage counts in
    /// this root's totals. It is working while its own turn is or an agent
    /// it started still is (`ScannerDecisionRules.foldedClaudeChildActivity`).
    /// The child's open background tasks stay on this root's badge.
    mutating func absorbHeadless(_ child: ClaudeRow, kind: ScannerDecisionRules.FoldedClaudeChild,
                                 displayName: String, now: Date) {
        let isWorking = ScannerDecisionRules.foldedClaudeChildActivity(
            kind: kind, currentTaskIsActive: child.isWorking, hasPendingToolCall: child.hasPendingToolCall,
            jsonlFileAge: child.transcriptAge,
            activeAgentCount: ScannerDecisionRules.activeChildAgentCount(
                in: child.subagents + child.processChildren.map(\.info))).isWorking
        absorb(child)
        backgroundTasks += ScannerDecisionRules.foldedClaudeChildBackgroundTasks(
            kind: kind, childTasks: child.backgroundTasks)
        processChildren.append(ClaudeProcessChild(
            info: SubagentInfo(
                id: child.id, displayName: displayName, description: "",
                subagentType: "process", model: child.usage?.model ?? "",
                tokenCount: child.totalTokens, estimatedCostUSD: child.totalCost, isActive: isWorking,
                startDate: child.currentTaskStart ?? child.startedAt,
                lastActiveDate: isWorking ? now : child.transcriptModifiedAt,
                didComplete: false,
                contextWindowUsed: child.usage?.contextWindowUsed,
                contextWindowLimit: child.usage?.knownContextWindowLimit),
            usageWasRead: child.transcriptWasRead, costIsCovered: child.totalCostCovered))
    }

    func collectorSession(now: Date) -> CollectorSession {
        let allAgents = subagents + processChildren.map(\.info)
        let activeAgents = ScannerDecisionRules.activeChildAgentCount(in: allAgents)
        let status = ExternalStateRules.rosterStatus(isAlive: true, isAuthoritative: true, isWorking: isWorking)
        let snapshot = LiveSessionSnapshot.Row(
            id: id, provider: "claude", displayName: displayName ?? "", status: status,
            contextFraction: usage?.contextUsageFraction,
            lastActivityAt: ExternalStateRules.lastActiveAt(lastEntryDate: lastEntryDate, startedAt: startedAt),
            operationalState: ExternalStateRules.operationalState(
                rosterStatus: status, activeChildAgentCount: activeAgents, backgroundTaskCount: backgroundTaskCount),
            activeAgentCount: activeAgents,
            runTimerStart: currentTaskStart)
        let model = TranscriptRowRules.readModel(usage?.model)
        // The context limit as catalogued for the model (or observed); the
        // fraction only against such a limit, never the display fallback.
        let contextLimit = usage?.knownContextWindowLimit
        let priced = TranscriptRowRules.claudeModelIsPriced(model)
        let children = allChildren()
        var session = CollectorSession(
            id: id,
            provider: "claude",
            displayName: displayName,
            role: "session",
            status: snapshot.status,
            operationalState: snapshot.operationalState,
            shellCount: transcriptWasRead ? backgroundTasks.lazy.filter { $0.kind == "shell" }.count : nil,
            monitorCount: transcriptWasRead ? backgroundTasks.lazy.filter { $0.kind == "monitor" }.count : nil,
            model: model,
            contextUsed: usage?.contextWindowUsed,
            contextLimit: contextLimit,
            contextFraction: contextLimit == nil ? nil : TranscriptRowRules.roundedFraction(snapshot.contextFraction),
            tokens: transcriptWasRead ? CollectorTokens(total: totalTokens, weekly: weeklyTokens) : nil,
            costs: costs(modelIsPriced: priced),
            timestamps: CollectorTimestamps(
                startedAt: startedAt,
                lastActiveAt: snapshot.lastActivityAt,
                currentTaskStartedAt: snapshot.runTimerStart),
            children: children)
        session.alsoKnownAs = knownAs.filter { $0 != id }
        return session
    }

    /// A sum is a price only while the latest model is priced and no usage in
    /// the sum was in a model without a price; the total and the week are
    /// judged on their own contributions.
    private func costs(modelIsPriced: Bool) -> CollectorCosts? {
        guard transcriptWasRead, modelIsPriced else { return nil }
        let total = totalCostCovered ? TranscriptRowRules.roundedCost(totalCost) : nil
        let weekly = weeklyCostCovered ? TranscriptRowRules.roundedCost(weeklyCost) : nil
        guard total != nil || weekly != nil else { return nil }
        return CollectorCosts(totalUSD: total, weeklyUSD: weekly)
    }

    /// Every agent row, dead ones kept as history and live ones bounded by
    /// the Mac's live budget.
    private func allChildren() -> [CollectorSession] {
        let rows = subagents.map {
            TranscriptRowRules.childRow($0, provider: "claude", usageWasRead: true,
                                        costIsCovered: !unpricedAgentIds.contains($0.id),
                                        modelIsPriced: TranscriptRowRules.claudeModelIsPriced)
        } + processChildren.map {
            TranscriptRowRules.childRow($0.info, provider: "claude", usageWasRead: $0.usageWasRead,
                                        costIsCovered: $0.costIsCovered,
                                        modelIsPriced: TranscriptRowRules.claudeModelIsPriced)
        }
        return TranscriptRowRules.boundedChildren(rows)
    }
}
