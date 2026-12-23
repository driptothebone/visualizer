import ClaudeVisualizerCore
import Foundation

/// Codex CLI sessions, read from Codex's own rollout files as shipped
/// (`<codex>/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl`) through the
/// Core code the Mac uses: `CodexParser` / `CodexTokenCountReducer`,
/// `CodexRolloutVisibility`, `CodexActivityRules` and
/// `CodexProcessIdentityRules`.
///
/// Liveness comes from the `ProcessTable`: a rollout is open when a trusted
/// Codex executable (`CodexProcessIdentityRules`, the same allowlist the Mac
/// applies) has it open. That replaces the Mac's `pgrep` + `lsof`.
///
/// `rateLimits` is Codex's own account reading: the `rate_limits` in the
/// rollouts' `token_count` events, harvested from every recent rollout
/// (displayed or not, F-078). Its account stays unknown: the account id is
/// only in Codex's login file, which holds credentials and is never read.
///
/// Read-only: it never writes, locks or touches any Codex file or database
/// and never reads `auth.json`. Left out on purpose: goals (Codex's SQLite
/// store) and the app-server/Hermes quota lanes.
public final class CodexCollector: SessionCollector, @unchecked Sendable {
    public let provider = "codex"

    /// The user's home folder (one of the Codex install locations the trust
    /// rule accepts is `~/.local/bin/codex`).
    public let homeDirectory: URL
    /// `~/.codex`, or `$CODEX_HOME`.
    public let codexRoot: URL
    /// The time zone of the dated rollout folders and the weekly boundary.
    public let timeZone: TimeZone

    private let lock = NSLock()
    private var weekStart: Date?
    private let rollouts = IncrementalStateCache<CodexParserState>()
    /// Per rollout, whether it recorded token totals at all (the Core state
    /// starts at 0 and cannot tell "none yet" from "0").
    private let observations = IncrementalStateCache<TokenTotalsObservation>()
    /// Per rollout, whether any of its usage was in a model without a price.
    private let coverages = IncrementalStateCache<CodexPricingCoverage>()
    /// The root whose active member was shown last pass, so the row does not
    /// flip between equally active lineage members.
    private var representativeByRoot: [String: String] = [:]

    /// The rollout source label the Mac publishes (and the projection keeps).
    static let rolloutSource = "Codex CLI rollout"

    /// #194: how often T3 Code's own Codex folders are looked for again.
    public static let additionalRootsRefreshInterval = SourceRegistryCache.healthRefreshInterval
    /// #194: finds T3 Code's own Codex folders; the last answer and when.
    private let discoverAdditionalRoots: () -> [URL]
    private var sessionRoots: CodexSessionRoots
    private var additionalRootsFoundAt: Date?
    /// #206: the T3 conversation of each rollout (`T3ThreadTitles.conversations`).
    private let conversations: ([String: [String]]) -> [String: String]
    private let threadNames = CodexThreadNames()

    /// - Parameter additionalRoots: T3 Code's own Codex folders, asked again
    ///   every `additionalRootsRefreshInterval` (#194). Their rollouts are
    ///   rows too; a folder whose `sessions` is the primary one is read once.
    /// - Parameter conversations: the T3 conversation of each rollout, asked
    ///   only when rollouts share a folder (#206).
    public init(homeDirectory: URL, codexRoot: URL, timeZone: TimeZone = .current,
                additionalRoots: @escaping () -> [URL] = { [] },
                conversations: @escaping ([String: [String]]) -> [String: String] = { _ in [:] }) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.codexRoot = codexRoot.standardizedFileURL
        self.timeZone = timeZone
        self.discoverAdditionalRoots = additionalRoots
        self.conversations = conversations
        self.sessionRoots = CodexSessionRoots(primaryRoot: codexRoot.standardizedFileURL, additionalRoots: [])
    }

    /// The primary Codex root of `sources` (`SourceRegistry.current` honours
    /// `$CODEX_HOME`), then T3 Code's own Codex folders: the one an inherited
    /// `CODEX_HOME` names and those T3 Code's settings name (#194).
    public convenience init(sources: SourceRegistry, timeZone: TimeZone = .current,
                            conversations: @escaping ([String: [String]]) -> [String: String] = { _ in [:] }) {
        let named = sources.t3Sources(.codex).map(\.root)
        let home = sources.homeURL
        self.init(homeDirectory: sources.homeURL, codexRoot: sources.primary(.codex).root, timeZone: timeZone,
                  additionalRoots: { named + T3ProviderFolders.codexFolders(home: home).map(\.root) },
                  conversations: conversations)
    }

    private var sessionsDir: String { sessionRoots.primary }

    /// The Codex `sessions` folders this pass, T3 Code's looked for again at
    /// most every `additionalRootsRefreshInterval`.
    private func roots(now: Date) -> CodexSessionRoots {
        if let foundAt = additionalRootsFoundAt, now >= foundAt,
           now.timeIntervalSince(foundAt) < Self.additionalRootsRefreshInterval {
            return sessionRoots
        }
        sessionRoots = CodexSessionRoots(primaryRoot: codexRoot, additionalRoots: discoverAdditionalRoots())
        additionalRootsFoundAt = now
        return sessionRoots
    }

    public func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        lock.lock()
        defer { lock.unlock() }
        let week = WeeklyCalendar.mondayWeekStart(containing: now, timeZone: timeZone)
        if weekStart != week {
            rollouts.removeAll()
            observations.removeAll()
            coverages.removeAll()
            weekStart = week
        }
        defer {
            rollouts.endPass()
            observations.endPass()
            coverages.endPass()
        }

        let roots = self.roots(now: now)
        // The primary folder as before: missing is no rows (or, with T3
        // Code's folders, empty), unreadable is the tool unread. A T3 Code
        // folder that is not a readable folder is left out on its own (#194).
        var listed: [String] = []
        if let sessionsAttributes = try? FileManager.default.attributesOfItem(atPath: sessionsDir) {
            guard sessionsAttributes[.type] as? FileAttributeType == .typeDirectory else { throw ToolFilesUnreadable() }
            listed.append(sessionsDir)
        } else {
            if try TranscriptFiles.optionalListing(sessionsDir) != nil { throw ToolFilesUnreadable() }
            if roots.additional.isEmpty { return CollectorReading(sessions: []) }
        }
        for folder in roots.additional where (try? TranscriptFiles.optionalListing(folder)) != nil {
            listed.append(folder)
        }
        guard !listed.isEmpty else { return CollectorReading(sessions: []) }

        let owners = try openRolloutOwners(processes: processes, roots: roots, listed: listed)
        // Session rows: today's and yesterday's rollouts, clustered as on the
        // Mac; a dated folder of the primary one that exists but cannot be
        // read is unread.
        let dated = try recentRolloutFiles(now: now, strict: true, roots: roots, listed: listed)
        let recent = CodexRolloutVisibility.recentSessionSelection(
            files: dated, now: now, window: DomainTiming.Codex.recentRolloutWindow,
            clusterWindow: DomainTiming.Codex.recentRolloutClusterWindow)
        let selection = CodexRolloutVisibility.selectVisibleRollouts(
            recentPaths: recent, openPaths: Set(owners.keys), previousSessionIds: [])

        var rows: [CodexRow] = []
        var seen = Set<String>()
        var quota: [ScannerDecisionRules.CodexQuotaObservation] = []
        for path in selection.visiblePaths {
            let sessionId = CodexRolloutVisibility.sessionId(fromRolloutPath: path)
            guard seen.insert(sessionId).inserted else { continue }
            let (state, observation, coverage) = try parse(path, weekStart: week)
            let row = CodexRow(path: path, sessionId: sessionId, state: state, ownerPid: owners[path],
                               weekStart: week, now: now, tokensObserved: observation.observed,
                               totalCostCovered: !coverage.unpricedTotal,
                               weeklyCostCovered: !coverage.unpricedWeekly)
            // #194: only the primary folder's rollouts are this account's.
            if roots.feedsAccount(path) {
                quota.append(.init(isDisplayable: row.isDisplayable, rateLimits: state.latestRateLimits))
            }
            if row.isDisplayable { rows.append(row) }
        }
        // The account quota: every rollout of the last day (bounded), not
        // only displayed ones. Finished one-shot runs carry the freshest
        // reading on a machine that only runs headless Codex. The primary
        // folder's only (#194).
        let harvestFiles = listed.contains(sessionsDir)
            ? (try? recentRolloutFiles(now: now, strict: false, roots: roots, listed: [sessionsDir])) ?? [] : []
        let harvest = CodexRolloutVisibility.quotaHarvestSelection(
            files: harvestFiles, now: now,
            window: DomainTiming.Codex.quotaHarvestWindow, limit: DomainTiming.Codex.quotaHarvestFileLimit)
        for file in harvest where !selection.visiblePaths.contains(file.path) {
            quota.append(.init(isDisplayable: false, rateLimits: try parse(file.path, weekStart: week).0.latestRateLimits))
        }
        let limits = ScannerDecisionRules.harvestCodexRateLimits(base: nil, observations: quota)

        // No rollout open by a trusted Codex process: every row would be
        // dead (the Mac returns early with no rows); the quota still stands.
        let lineageRoots = owners.isEmpty ? [] : groupByLineage(rows, now: now)
        return CollectorReading(sessions: lineageRoots.map { row in
                                    row.collectorSession(now: now, name: displayName(of: row, roots: roots))
                                },
                                rateLimits: limits.flatMap { Self.rateLimits($0, now: now) })
    }

    /// A rollout through the cache. A rollout that is there but cannot be
    /// read in full makes the tool unread this pass (throws), also when an
    /// earlier pass read it; a rollout that vanished reads as empty.
    private func parse(_ path: String, weekStart: Date) throws
        -> (CodexParserState, TokenTotalsObservation, CodexPricingCoverage) {
        let state = rollouts.state(for: path) { CodexParserState() }
        let observation = observations.state(for: path) { TokenTotalsObservation() }
        let coverage = coverages.state(for: path) { CodexPricingCoverage() }
        guard let size = try TranscriptFiles.readableSize(path) else { return (state, observation, coverage) }
        // Core keeps its cumulative totals across a truncation; so does this.
        if size < state.byteOffset {
            observation.rewind()
            coverage.rewind()
        }
        CodexParser.parseIncremental(from: path, into: state, weekStart: weekStart)
        try TranscriptFiles.requireConsumed(state.byteOffset, of: size)
        try observation.advance(path: path, to: state.byteOffset)
        try coverage.advance(path: path, to: state.byteOffset, weekStart: weekStart)
        return (state, observation, coverage)
    }

    // MARK: - Processes

    /// Rollout path → the trusted Codex process that has it open. A trusted
    /// process whose open files cannot be read while it is still running
    /// makes the pass unread (as a failed `lsof` does on the Mac); one that
    /// exited in between is simply gone.
    private func openRolloutOwners(processes: ProcessTable, roots: CodexSessionRoots,
                                   listed: [String]) throws -> [String: Int] {
        // Each folder's real path and its configured spelling; the configured
        // spelling is what is published. A pid's open files are read once.
        guard let matcher = roots.openFileMatcher(
            listed: listed, realPath: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
            matchConfiguredSpelling: true) else { throw ToolFilesUnreadable() }
        var owners: [String: Int] = [:]
        let trusted = processes.processes().filter { process in
            guard let executable = process.executablePath,
                  (executable as NSString).lastPathComponent == "codex" else { return false }
            return CodexProcessIdentityRules.isTrustedExecutablePath(
                executable, homeDirectory: homeDirectory.path, codexHome: codexRoot.path)
                || CodexNpmNativeExecutable.isStockInstall(executable)
        }.sorted { $0.pid < $1.pid }
        for process in trusted {
            guard let paths = processes.openFilePaths(pid: process.pid) else {
                if processes.process(pid: process.pid) == nil { continue }
                throw ToolFilesUnreadable()
            }
            for path in paths {
                guard let key = matcher.configuredPath(forOpenPath: path) else { continue }
                owners[key] = owners[key] ?? Int(process.pid)
            }
        }
        return owners
    }

    /// Today's and yesterday's rollouts with their modification dates, from
    /// each listed folder, the primary first; a rollout copied into two
    /// folders once. With `strict`, a dated folder of the primary one that
    /// cannot be read throws; one of a T3 Code folder leaves that folder out.
    private func recentRolloutFiles(now: Date, strict: Bool, roots: CodexSessionRoots,
                                    listed: [String]) throws -> [CodexRolloutVisibility.DatedFile] {
        var files: [CodexRolloutVisibility.DatedFile] = []
        for folder in listed {
            if folder == roots.primary {
                files += try recentRolloutFiles(in: folder, now: now, strict: strict)
            } else if let extra = try? recentRolloutFiles(in: folder, now: now, strict: strict) {
                files += extra
            }
        }
        return listed.count == 1 ? files : CodexSessionRoots.distinctByFileName(files, path: \.path)
    }

    private func recentRolloutFiles(in sessionsDir: String, now: Date, strict: Bool) throws -> [CodexRolloutVisibility.DatedFile] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var files: [CodexRolloutVisibility.DatedFile] = []
        for offset in 0...1 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            guard let year = parts.year, let month = parts.month, let date = parts.day else { continue }
            let folder = "\(sessionsDir)/\(year)/\(String(format: "%02d", month))/\(String(format: "%02d", date))"
            let names: [String]
            if strict {
                guard let listed = try TranscriptFiles.optionalListing(folder) else { continue }
                names = listed
            } else {
                guard let listed = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
                names = listed
            }
            for name in names.sorted() where name.hasSuffix(".jsonl") {
                let path = "\(folder)/\(name)"
                guard let attributes = TranscriptFiles.attributes(path),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let modified = attributes[.modificationDate] as? Date else { continue }
                files.append(.init(path: path, modDate: modified))
            }
        }
        return files
    }

    /// The folder a person named, else Codex's own name for the session,
    /// else none (#206). T3's title replaces it (`T3NamedCollector`).
    private func displayName(of row: CodexRow, roots: CodexSessionRoots) -> String? {
        if let label = row.cwd.flatMap(SessionFolderName.label(forWorkingDirectory:)) { return label }
        guard let sessions = roots.root(of: row.path) else { return nil }
        return threadNames.name(sessionID: row.sessionId, codexFolder: (sessions as NSString).deletingLastPathComponent)
            .flatMap(T3DashboardTitles.shareable)
    }

    // MARK: - Lineage

    /// The Mac's `groupCodexSessionsByLineage`: explicit `parent_thread_id`
    /// chains first, then the same-cwd fallback, where each T3 conversation
    /// stays its own row (#206); members become `codex-session` agents of
    /// their root.
    private func groupByLineage(_ rows: [CodexRow], now: Date) -> [CodexRow] {
        let byId = Dictionary(rows.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        let conversationOf = Set(rows.map(\.cwd)).count < rows.count
            ? conversations(byId.mapValues { [$0.sessionId] }) : [:]
        let groups = CodexRolloutVisibility.lineageGroups(nodes: rows.map {
            CodexRolloutLineageNode(sessionId: $0.sessionId, parentThreadId: $0.parentThreadId,
                                    cwd: $0.cwd ?? "Unknown", startedAt: $0.startedAt ?? now,
                                    conversation: conversationOf[$0.sessionId])
        })
        var result: [CodexRow] = []
        for lineage in groups {
            let group = lineage.memberSessionIds.compactMap { byId[$0] }
            guard var root = byId[lineage.rootSessionId], !group.isEmpty else { continue }
            let byActivity = group.sorted {
                let lhs = $0.lastEntryDate ?? $0.startedAt ?? .distantPast
                let rhs = $1.lastEntryDate ?? $1.startedAt ?? .distantPast
                if lhs != rhs { return lhs > rhs }
                return $0.sessionId < $1.sessionId
            }
            let active = group.filter(\.isWorking).sorted {
                let lhs = $0.startedAt ?? .distantPast, rhs = $1.startedAt ?? .distantPast
                if lhs != rhs { return lhs < rhs }
                return $0.sessionId < $1.sessionId
            }
            let previous = representativeByRoot[root.sessionId]
            let activeRepresentative = previous.flatMap { id in active.first { $0.sessionId == id } } ?? active.first
            let representative = activeRepresentative ?? root
            representativeByRoot[root.sessionId] = representative.sessionId
            root.adoptRepresentative(representative, active: activeRepresentative,
                                     anyAlive: group.contains(where: \.isAlive),
                                     lastEntryDate: group.compactMap(\.lastEntryDate).max())
            let children = byActivity.filter { $0.sessionId != root.sessionId }
            let names = Dictionary(uniqueKeysWithValues: SameCwdGrouping.nameCodexChildren(
                children.map { .init(id: $0.sessionId, startedAt: $0.startedAt ?? now) }).map { ($0.id, $0.displayName) })
            for child in children {
                root.absorb(child)
                root.agents.removeAll { $0.info.id == child.sessionId }
                root.agents.append(CodexAgent(info: SubagentInfo(
                    id: child.sessionId, displayName: names[child.sessionId] ?? "Rollout", description: "",
                    subagentType: "codex-session", model: child.model ?? "",
                    tokenCount: child.totalTokens, estimatedCostUSD: child.totalCost, isActive: child.isWorking,
                    startDate: child.startedAt,
                    lastActiveDate: child.isWorking ? now : child.modifiedAt,
                    didComplete: !child.isAlive,
                    contextWindowUsed: child.usage?.contextWindowUsed,
                    contextWindowLimit: child.contextLimit,
                    contextCapacitySource: child.contextCapacitySource),
                    usageWasRead: child.tokensObserved, pricedModel: child.usage?.model,
                    costIsCovered: child.totalCostCovered))
            }
            result.append(root)
        }
        representativeByRoot = representativeByRoot.filter { id, _ in result.contains { $0.sessionId == id } }
        return result.sorted {
            if $0.isWorking != $1.isWorking { return $0.isWorking }
            let lhs = $0.lastEntryDate ?? $0.startedAt ?? .distantPast
            let rhs = $1.lastEntryDate ?? $1.startedAt ?? .distantPast
            if lhs != rhs { return lhs > rhs }
            return $0.sessionId < $1.sessionId
        }
    }

    // MARK: - Rate limits

    /// The Mac's rollout-lane export (`rateLimitsExport` with source
    /// `Codex CLI rollout`): a window's display value only while it is
    /// current, so an expired reading never reads as a real 0%.
    static func rateLimits(_ limits: RateLimits, now: Date) -> CollectorRateLimits? {
        func window(_ window: RateLimits.RateWindow?) -> CollectorRateWindow? {
            guard let window else { return nil }
            let validity = QuotaWindowValidity(window: window, source: rolloutSource, currentReadSucceeded: true, now: now)
            return CollectorRateWindow(
                usagePercent: validity.isCurrent ? window.effectivePercentage(now: now) : nil,
                reportedPercent: window.usedPercentage,
                resetsAt: window.resetsAt,
                observedAt: window.observedAt,
                isStale: !validity.isCurrent,
                validUntil: validity.validUntil,
                source: validity.source,
                reasonCode: validity.reason)
        }
        let fiveHour = window(limits.fiveHour)
        let weekly = window(limits.sevenDay)
        guard fiveHour != nil || weekly != nil else { return nil }
        return CollectorRateLimits(fiveHour: fiveHour, weekly: weekly, weeklySource: rolloutSource,
                                   weeklyFetchedAt: limits.sevenDay?.observedAt, weeklyAccountFingerprint: nil)
    }
}

/// The native `codex` executable of a stock npm install (`npm i -g
/// @openai/codex`). The npm package starts a Node launcher, which runs this
/// binary; the process that holds the rollout open is the binary, whose path
/// the Core trust rule (`CodexProcessIdentityRules`, shared with the Mac and
/// unchanged) does not list. The Linux collector accepts exactly the layouts
/// npm itself writes, and nothing looser:
///
///     …/node_modules/@openai/codex/vendor/<triple>/bin/codex
///     …/node_modules/@openai/codex-linux-<arch>/vendor/<triple>/bin/codex
///
/// (the launcher `codex-cli/bin/codex.js` resolves the platform package's
/// `vendor`, else its own, and spawns `<triple>/bin/codex`; older releases
/// used `<triple>/codex/codex` in the same places, also accepted). The
/// platform package may also sit nested under `@openai/codex/node_modules/`,
/// with `<triple>` a Linux target of `<arch>`, after symlinks resolve. The file
/// must be a regular executable that only its owner can write and that
/// belongs to root or the collector's own user, so a binary somebody else
/// dropped into a folder of that shape is not trusted by its name.
enum CodexNpmNativeExecutable {
    /// `package` → the CPU names it may hold a build for.
    private static let packages: [String: Set<String>] = [
        "codex": ["x86_64", "aarch64"],
        "codex-linux-x64": ["x86_64"],
        "codex-linux-arm64": ["aarch64"],
    ]

    static func isStockInstall(_ executablePath: String) -> Bool {
        guard !executablePath.isEmpty else { return false }
        let actual = URL(fileURLWithPath: executablePath).standardizedFileURL.resolvingSymlinksInPath().path
        let parts = URL(fileURLWithPath: actual).pathComponents
        // [..., "node_modules", "@openai", <package>, "vendor", <triple>, "bin" | "codex", "codex"]
        guard parts.count >= 8, parts.count <= 64,
              parts[parts.count - 1] == "codex", ["bin", "codex"].contains(parts[parts.count - 2]),
              parts[parts.count - 4] == "vendor",
              parts[parts.count - 6] == "@openai", parts[parts.count - 7] == "node_modules",
              let cpus = packages[parts[parts.count - 5]] else { return false }
        let triple = parts[parts.count - 3]
        guard let cpu = cpus.first(where: { triple.hasPrefix($0 + "-unknown-linux-") }),
              ["musl", "gnu"].contains(String(triple.dropFirst(cpu.count + "-unknown-linux-".count))) else { return false }
        var info = stat()
        guard stat(actual, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_mode & 0o111 != 0, info.st_mode & 0o022 == 0,
              info.st_uid == 0 || info.st_uid == geteuid() else { return false }
        return true
    }
}

/// Whether a rollout recorded Codex token totals (a `token_count` event with
/// `total_token_usage.total_tokens`). A rollout that never did — a fresh
/// session, one that has only metadata — has no token total yet, which is
/// not the same as a total of 0. Re-reads the Core parser's own lines.
final class TokenTotalsObservation {
    private let scan = ConsumedLineScan()
    private(set) var observed = false

    /// The file was truncated. Core keeps the totals it had counted, so
    /// `observed` stays; only the re-read starts over.
    func rewind() { scan.rewind() }

    func advance(path: String, to target: Int) throws {
        if target < scan.offset { scan.rewind() }
        guard !observed else { return }
        try scan.advance(path: path, to: target) { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("token_count"),
                  let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["type"] as? String == "event_msg",
                  let payload = json["payload"] as? [String: Any],
                  payload["type"] as? String == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let totals = info["total_token_usage"] as? [String: Any],
                  totals["total_tokens"] is NSNumber else { return }
            observed = true
        }
    }
}

/// Which of a rollout's Codex usage has no price. Core prices each
/// `token_count` delta at the model current at that line (an unlisted model
/// adds 0) and keeps only the sum, so a rollout that switched from an
/// unlisted model to a listed one would show the listed part as the whole
/// cost. This re-reads the Core parser's own lines with the same model rule
/// (the first identified `session_meta`, then each `turn_context`), the same
/// reducer and the same week rule, and notes deltas whose model has no price.
final class CodexPricingCoverage {
    private let scan = ConsumedLineScan()
    private var model: String?
    private var identified = false
    private var totals = CodexTokenCountTotals()
    private(set) var unpricedTotal = false
    private(set) var unpricedWeekly = false

    /// The file was truncated. Core forgets the model and identity but keeps
    /// its cumulative totals and the costs summed from them; so does this.
    func rewind() {
        scan.rewind()
        model = nil
        identified = false
    }

    func advance(path: String, to target: Int, weekStart: Date) throws {
        if target < scan.offset { rewind() }
        try scan.advance(path: path, to: target) { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = json["payload"] as? [String: Any] else { return }
            switch json["type"] as? String {
            case "session_meta":
                guard !identified else { return }
                identified = payload["id"] is String
                if let next = payload["model"] as? String { model = next }
            case "turn_context":
                if let next = payload["model"] as? String { model = next }
            case "event_msg":
                guard payload["type"] as? String == "token_count" else { return }
                let previous = totals
                let priced = model ?? "unknown"
                let reduction = CodexTokenCountReducer.reduce(payload: payload, previousTotals: previous, model: priced)
                totals = reduction.totals
                let added = reduction.deltaTotalTokens > 0 || reduction.deltaInputTokens > 0
                    || reduction.deltaCachedInputTokens > 0 || reduction.totals.outputTokens > previous.outputTokens
                guard added, ModelPricingRegistry.knownCodexPricing(forModel: priced) == nil else { return }
                unpricedTotal = true
                if let stamp = json["timestamp"] as? String, let date = try? Date(stamp, strategy: .iso8601),
                   date >= weekStart { unpricedWeekly = true }
            default:
                return
            }
        }
    }
}

/// A child agent with what its usage fields mean.
struct CodexAgent {
    let info: SubagentInfo
    /// False for spawned collab agents: the parent rollout records no usage
    /// for them (the Mac shows 0), so their tokens and cost are unknown.
    let usageWasRead: Bool
    /// The model the agent's price is looked up by (the Mac uses usage's).
    let pricedModel: String?
    /// None of the agent's own usage was in a model without a price.
    var costIsCovered = true
}

/// One displayed rollout (the fields of the Mac's Codex `ClaudeSession` the
/// export uses).
struct CodexRow {
    let path: String
    let sessionId: String
    let parentThreadId: String?
    let cwd: String?
    let startedAt: Date?
    let modifiedAt: Date?
    /// A trusted Codex process has this rollout open.
    var isAlive: Bool
    var usage: TokenUsage?
    let runtimeModel: String?
    let contextWindowHint: Int?
    var isWorking: Bool
    var currentTaskStart: Date?
    var lastEntryDate: Date?
    var totalTokens: Int
    var totalCost: Double
    var weeklyTokens: Int
    var weeklyCost: Double
    var backgroundTaskCount: Int
    var agents: [CodexAgent]
    let isDisplayable: Bool
    /// Some rollout of this row recorded token totals (this one's own, or an
    /// absorbed lineage member's). Without one the totals above are not 0,
    /// they are unknown.
    var tokensObserved: Bool
    /// No usage summed into `totalCost` / `weeklyCost` (this rollout's own,
    /// or an absorbed lineage member's) was in a model without a price.
    var totalCostCovered: Bool
    var weeklyCostCovered: Bool

    init(path: String, sessionId: String, state: CodexParserState, ownerPid: Int?, weekStart: Date, now: Date,
         tokensObserved: Bool, totalCostCovered: Bool = true, weeklyCostCovered: Bool = true) {
        self.path = path
        self.sessionId = sessionId
        self.tokensObserved = tokensObserved
        self.totalCostCovered = totalCostCovered
        self.weeklyCostCovered = weeklyCostCovered
        isAlive = ownerPid != nil
        let modified = TranscriptFiles.modificationDate(path)
        let age = modified.map { now.timeIntervalSince($0) } ?? .infinity
        let stats = CodexParser.snapshot(from: state, jsonlPath: path, weekStart: weekStart)
        let working = CodexActivityRules.taskIsActive(taskIsOpen: state.taskIsOpen, fileAge: age,
                                                      hasActiveTools: !state.activeTools.isEmpty,
                                                      isProcessOpen: ownerPid != nil)
        parentThreadId = state.parentThreadId
        cwd = state.cwd
        startedAt = state.startedAt
        modifiedAt = modified
        usage = stats.usage
        runtimeModel = state.model
        contextWindowHint = state.contextWindowLimit
        isWorking = working
        currentTaskStart = working ? state.currentTurnStartedAt : nil
        lastEntryDate = stats.lastEntryDate
        totalTokens = stats.totalTokensConsumed
        totalCost = stats.estimatedCostUSD
        weeklyTokens = stats.weeklyTokensConsumed
        weeklyCost = stats.weeklyCostUSD
        backgroundTaskCount = CodexBackgroundCommandRules.tasks(open: state.openBackgroundCommands,
                                                                ownerAlive: ownerPid != nil).count
        agents = state.spawnedAgents.values.sorted {
            let lhs = $0.spawnedAt ?? .distantPast, rhs = $1.spawnedAt ?? .distantPast
            if lhs != rhs { return lhs < rhs }
            return $0.threadId < $1.threadId
        }.enumerated().map { index, agent in
            let active = CodexActivityRules.spawnedAgentIsActive(isCompleted: agent.isCompleted, parentTaskIsActive: working)
            return CodexAgent(info: SubagentInfo(
                id: agent.threadId,
                displayName: agent.nickname.isEmpty ? "Agent \(index + 1)" : agent.nickname,
                description: "",
                subagentType: agent.role.isEmpty ? "collab" : agent.role,
                model: agent.model, tokenCount: 0, estimatedCostUSD: 0, isActive: active,
                startDate: agent.spawnedAt,
                lastActiveDate: active ? now : (modified ?? agent.spawnedAt),
                didComplete: !active), usageWasRead: false, pricedModel: agent.model)
        }
        isDisplayable = CodexRolloutVisibility.shouldDisplayParsedRollout(isOpen: ownerPid != nil,
                                                                          currentTaskIsActive: working)
    }

    /// The rollout's own model: its latest usage, else its declared model.
    var model: String? { TranscriptRowRules.readModel(usage?.model ?? runtimeModel) }

    /// The Mac's Codex `resolvedContextWindowLimit`: observed, else the
    /// exact-model catalogue; never a guess.
    var contextLimit: Int? {
        if let usage { return usage.knownContextWindowLimit }
        return TranscriptRowRules.positive(contextWindowHint)
            ?? model.flatMap { ModelPricingRegistry.exactCodexContextWindowLimit(forModel: $0) }
    }

    var contextCapacitySource: ContextCapacitySource? {
        if let usage { return usage.contextCapacitySource }
        if TranscriptRowRules.positive(contextWindowHint) != nil { return .observed }
        return contextLimit == nil ? .unavailable : .estimated
    }

    /// A lineage root shows its active member (or itself) and is alive while
    /// any member's rollout is open.
    mutating func adoptRepresentative(_ representative: CodexRow, active: CodexRow?, anyAlive: Bool,
                                      lastEntryDate latest: Date?) {
        usage = representative.usage ?? usage
        currentTaskStart = active?.currentTaskStart
        isWorking = active != nil
        isAlive = anyAlive
        lastEntryDate = latest ?? lastEntryDate
    }

    mutating func absorb(_ child: CodexRow) {
        totalTokens += child.totalTokens
        totalCost += child.totalCost
        weeklyTokens += child.weeklyTokens
        weeklyCost += child.weeklyCost
        tokensObserved = tokensObserved || child.tokensObserved
        totalCostCovered = totalCostCovered && child.totalCostCovered
        weeklyCostCovered = weeklyCostCovered && child.weeklyCostCovered
    }

    /// The Mac prices a Codex row by its usage's model only; a sum is a price
    /// only while that model is priced and no usage in the sum was in a model
    /// without a price. The total and the week are judged on their own
    /// contributions.
    private var costs: CollectorCosts? {
        guard TranscriptRowRules.codexModelIsPriced(usage?.model) else { return nil }
        let total = totalCostCovered ? TranscriptRowRules.roundedCost(totalCost) : nil
        let weekly = weeklyCostCovered ? TranscriptRowRules.roundedCost(weeklyCost) : nil
        guard total != nil || weekly != nil else { return nil }
        return CollectorCosts(totalUSD: total, weeklyUSD: weekly)
    }

    func collectorSession(now: Date, name displayName: String?) -> CollectorSession {
        let infos = agents.map(\.info)
        let activeAgents = ScannerDecisionRules.activeChildAgentCount(in: infos)
        let status = ExternalStateRules.rosterStatus(isAlive: isAlive, isAuthoritative: true,
                                                     isWorking: isWorking)
        let snapshot = LiveSessionSnapshot.Row(
            id: sessionId, provider: "codex", displayName: displayName ?? "", status: status,
            contextFraction: usage?.contextUsageFraction,
            lastActivityAt: startedAt.map { ExternalStateRules.lastActiveAt(lastEntryDate: lastEntryDate, startedAt: $0) }
                ?? lastEntryDate,
            operationalState: ExternalStateRules.operationalState(
                rosterStatus: status, activeChildAgentCount: activeAgents, backgroundTaskCount: backgroundTaskCount),
            activeAgentCount: activeAgents,
            runTimerStart: currentTaskStart)
        let rows = agents.map { agent in
            TranscriptRowRules.childRow(agent.info, provider: "codex", usageWasRead: agent.usageWasRead,
                                        costIsCovered: agent.costIsCovered,
                                        modelIsPriced: { _ in TranscriptRowRules.codexModelIsPriced(agent.pricedModel) })
        }
        return CollectorSession(
            id: sessionId,
            provider: "codex",
            displayName: displayName,
            role: "session",
            status: snapshot.status,
            operationalState: snapshot.operationalState,
            shellCount: backgroundTaskCount,
            monitorCount: 0,
            model: model,
            contextUsed: usage?.contextWindowUsed,
            contextLimit: contextLimit,
            contextFraction: TranscriptRowRules.roundedFraction(snapshot.contextFraction),
            contextCapacitySource: contextCapacitySource,
            tokens: tokensObserved ? CollectorTokens(total: totalTokens, weekly: weeklyTokens) : nil,
            costs: costs,
            timestamps: CollectorTimestamps(
                startedAt: startedAt,
                lastActiveAt: snapshot.lastActivityAt,
                currentTaskStartedAt: snapshot.runTimerStart),
            children: TranscriptRowRules.boundedChildren(rows))
    }
}
