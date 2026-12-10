#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - Another Mac's history supplement (s128)

/// Measurement sources that only the history supplement writes. Every other
/// history fact keeps its lane's own source (`CLILedgerMeasurementSource`), so
/// reports, the allowlists and the week composition treat it like the lane.
public enum MachineHistoryMeasurementSource {
    /// Claude Code's own `~/.claude/stats-cache.json` daily tokens (see
    /// `UsageLedgerMachineHistory.StatsCache`).
    public static let claudeStatsCache = "claude-code.stats_cache.v1"
    /// Claude desktop app agent-mode transcripts (Claude Code's JSONL format,
    /// written inside the app's VM under
    /// `~/Library/Application Support/Claude/local-agent-mode-sessions/**/.claude/projects/`).
    /// Harness `claudeCode` (the schema's harness set is closed); the source id
    /// and the project label name it.
    public static let claudeDesktopAgentMode = "claude-desktop.agent_mode_usage.v1"
    public static let all: [String] = [claudeStatsCache, claudeDesktopAgentMode]
}

/// Usage history of ANOTHER Mac that its own Visualizer ledger never held,
/// dropped beside that Mac's data folder as
/// `~/Library/Application Support/visualizer/import/<name>/history/`:
///
/// | path in `history/` | taken as |
/// | --- | --- |
/// | `stats-cache.json` | Claude Code's daily per-model input+output (+ lifetime cache), corrected per line → per response, `lowerBound` |
/// | `codex-archived_sessions/rollout-*.jsonl` | Codex rollouts (`~/.codex/archived_sessions`), read by the Codex lane's reader |
/// | `claude-projects/<projDir>/…` | Claude Code transcripts, read by the Claude lane's reader (one response counted once) |
/// | `claude-desktop-agent-mode/**/.claude/projects/…` | Claude desktop agent-mode transcripts, same reader; `audit.jsonl` is NOT read (its totals repeat the transcripts) |
///
/// Facts land under that Mac's installation (the one its machine import
/// uses), in their OWN event-id namespace (`peer-history-v1:`) with their OWN
/// receipt (`machine-history:<installation>`): an update replaces the whole
/// history set, never adds to it, and neither the dropped-folder import nor
/// the live Other-Mac sync (`peer-import-v1:`) can delete or supersede it.
///
/// Never double counted against that machine's imported facts (read from this
/// ledger at plan time, whichever path brought them):
/// * a day is never added to a week that machine's reports read from its
///   WEEKLY total (a week facts, no day facts for that harness) — a day fact
///   there would make the composed read drop the whole weekly total;
/// * a transcript's (source, day, session) already present is dropped, and a
///   Codex thread already present is dropped whole (a rollout is read whole);
/// * a stats-cache day on which that machine has any Claude Code day fact is
///   dropped (stats-cache is an aggregate of every session that day);
/// * a session this Mac's own ledger holds is dropped (echo guard).
/// The plan is re-made whenever its inputs or that machine's facts change, so
/// a later live sync that brings a day the history also has removes it from
/// the history on the next launch.
public enum UsageLedgerMachineHistory {
    public static let version = "machine-history-v1"
    public static let receiptSourceKind = "machine-history"
    public static let eventIDPrefix = "peer-history-v1:"
    /// `~/Library/Application Support/visualizer/import/<name>/<directoryName>/`.
    public static let directoryName = "history"
    public static let statsCacheFileName = "stats-cache.json"
    public static let codexArchivedDirectoryName = "codex-archived_sessions"
    public static let claudeProjectsDirectoryName = "claude-projects"
    public static let desktopAgentModeDirectoryName = "claude-desktop-agent-mode"
    /// The project label every desktop agent-mode fact carries (the VM's
    /// working directories are random names that say nothing).
    public static let desktopAgentModeProjectLabel = "Claude desktop agent mode"
    /// `ledger_metadata` key prefix holding the digest of the inputs the
    /// current history import was planned from (skip a re-read when equal).
    static let inputsMetadataPrefix = "machine_history.inputs."

    public static let maximumStatsCacheBytes = 8 * 1024 * 1024
    /// Transcript bytes one plan may read, all files together.
    public static let maximumTranscriptBytes: Int64 = 2 * 1024 * 1024 * 1024
    public static let maximumFiles = 20_000
    public static let maximumFacts = 200_000
    static let maximumSearchDepth = 8

    static func receiptIdentity(installationID: String) -> String {
        "\(receiptSourceKind):\(installationID)"
    }

    // MARK: Plan

    public struct Summary: Equatable, Sendable {
        /// Candidate facts per measurement source, before the guards.
        public var candidates: [String: Int] = [:]
        /// Facts kept per measurement source.
        public var kept: [String: Int] = [:]
        /// Facts dropped, by reason.
        public var dropped: [String: Int] = [:]
        public var filesRead = 0
        public var notes: [String] = []
        public init() {}
    }

    public struct Plan: Equatable, Sendable {
        public let installationID: String
        public let machineID: String
        public let label: String
        public let contentDigest: String
        public let facts: [UsageLedgerFact]
        public let summary: Summary
    }

    public enum Outcome: Equatable, Sendable {
        case imported(sequence: Int, factCount: Int, summary: Summary)
        /// Inputs and that machine's facts unchanged since the current import.
        case unchanged
        case skipped(String)
    }

    enum CandidateKind { case statsCache, claudeTranscript, desktopAgentMode, codexRollout }

    /// Plans the history of one machine. Reads only.
    public static func plan(
        historyFolder folder: URL,
        installationID: String,
        machineID: String,
        label: String,
        store: UsageLedgerStore,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) throws -> Plan {
        var summary = Summary()
        let index = try store.importedMachineFactIndex(installationID: installationID)
        let localSessions = try store.localChildSessions(
            measurementSources: CLILedgerMeasurementSource.all + [MachineHistoryMeasurementSource.claudeDesktopAgentMode]
        )

        var candidates: [(kind: CandidateKind, fact: UsageLedgerFact)] = []
        // 1. Claude Code's stats cache.
        let statsURL = folder.appendingPathComponent(statsCacheFileName)
        if FileManager.default.fileExists(atPath: statsURL.path) {
            switch StatsCache.read(statsURL) {
            case .success(let cache):
                summary.filesRead += 1
                for fact in try cache.facts(installationID: installationID, pricing: pricing) {
                    candidates.append((.statsCache, fact))
                }
            case .failure(let reason):
                summary.notes.append("stats_cache_\(reason.rawValue)")
            }
        }
        // 2–4. Transcripts, read whole by the lanes' own reader.
        var budget = maximumTranscriptBytes
        func readAll(_ files: [CLILedgerSourceFile], kind: CandidateKind) throws {
            for file in files.sorted(by: { $0.cursorID < $1.cursorID }) {
                guard summary.filesRead < maximumFiles else {
                    summary.notes.append("file_limit_reached")
                    return
                }
                guard file.sizeBytes <= budget else {
                    summary.notes.append("transcript_byte_limit_reached")
                    return
                }
                budget -= file.sizeBytes
                let facts: [UsageLedgerFact]? = try autoreleasepool {
                    guard let read = CLILedgerReader.read(
                        file: file, from: nil, basis: UsageLedgerCursorBasis(), byteBudget: Int64.max,
                        coverage: .everything, pricing: pricing
                    ) else { return nil }
                    var adjusted = read
                    if kind == .desktopAgentMode { adjusted.buckets = relabelled(read.buckets, desktopAgentModeProjectLabel) }
                    return try CLILedgerPlanner.facts(
                        file: file, read: adjusted, installationID: installationID, pricing: pricing
                    ) { _ in nil }
                }
                guard var facts else {
                    summary.notes.append("unreadable_transcript")
                    continue
                }
                summary.filesRead += 1
                if kind == .desktopAgentMode {
                    for index in facts.indices {
                        facts[index].measurementSource = MachineHistoryMeasurementSource.claudeDesktopAgentMode
                    }
                }
                candidates += facts.map { (kind, $0) }
            }
        }
        try readAll(codexFiles(folder.appendingPathComponent(codexArchivedDirectoryName, isDirectory: true)),
                    kind: .codexRollout)
        try readAll(CLILedgerDiscovery.claudeFiles(
            projectsRoot: folder.appendingPathComponent(claudeProjectsDirectoryName, isDirectory: true)
        ), kind: .claudeTranscript)
        try readAll(desktopAgentModeFiles(folder.appendingPathComponent(desktopAgentModeDirectoryName, isDirectory: true)),
                    kind: .desktopAgentMode)

        // The guards, then the history namespace.
        var facts: [UsageLedgerFact] = []
        for (kind, fact) in candidates {
            summary.candidates[fact.measurementSource, default: 0] += 1
            if let reason = dropReason(kind: kind, fact: fact, index: index, localSessions: localSessions) {
                summary.dropped[reason, default: 0] += 1
                continue
            }
            summary.kept[fact.measurementSource, default: 0] += 1
            facts.append(rekey(fact, installationID: installationID))
        }
        guard facts.count <= maximumFacts else { throw UsageLedgerError.limitTooLarge(facts.count) }
        facts.sort { ($0.measurementSource, $0.sourceEventID) < ($1.measurementSource, $1.sourceEventID) }
        let digestParts = [version, UsageLedgerLegacyCorrection.current.version, StatsCache.version,
                           "label:\(label)", "installation:\(installationID)"] + facts.map(\.contentDigest)
        return Plan(
            installationID: installationID,
            machineID: machineID,
            label: label,
            contentDigest: CLILedgerText.sha256Hex(digestParts.joined(separator: "\n")),
            facts: facts,
            summary: summary
        )
    }

    /// Why one candidate is not taken (nil = taken). See the type comment.
    static func dropReason(
        kind: CandidateKind,
        fact: UsageLedgerFact,
        index: UsageLedgerStore.ImportedMachineFactIndex,
        localSessions: [String: Set<String>]
    ) -> String? {
        guard let day = fact.dayKey, let date = AccountingCalendar.date(fromDayKey: day) else { return "not_a_day_fact" }
        let week = AccountingCalendar.weekKey(for: date)
        let harnessWeek = "\(fact.harness.rawValue)|\(week)"
        if index.weeksWithTotals.contains(harnessWeek), !index.weeksWithDays.contains(harnessWeek) {
            return "week_read_from_its_weekly_total"
        }
        switch kind {
        case .statsCache:
            if index.claudeCodeDays.contains(day) { return "day_has_transcript_facts" }
        case .claudeTranscript, .desktopAgentMode:
            guard let session = fact.childSessionID else { return nil }
            // Live peer facts arrive with pseudonymized session ids (peer wire v2);
            // a history file carries the raw id. Match either form, or the same
            // session-day would be counted twice.
            let forms = [session, PeerUsageExchange.pseudonym("session", session)]
            if forms.contains(where: { form in
                index.daySessions.contains("\(CLILedgerMeasurementSource.claudeCode)|\(day)|\(form)")
                    || index.daySessions.contains("\(fact.measurementSource)|\(day)|\(form)")
            }) {
                return "session_day_already_imported"
            }
            if localSessions[fact.measurementSource]?.contains(session) == true
                || localSessions[CLILedgerMeasurementSource.claudeCode]?.contains(session) == true {
                return "session_known_to_this_mac"
            }
        case .codexRollout:
            guard let session = fact.childSessionID else { return nil }
            if index.codexThreads.contains(session)
                || index.codexThreads.contains(PeerUsageExchange.pseudonym("session", session)) {
                return "codex_thread_already_imported"
            }
            if localSessions[CLILedgerMeasurementSource.codexCLI]?.contains(session) == true {
                return "session_known_to_this_mac"
            }
        }
        return nil
    }

    /// One fact in this machine's history namespace, revision 0.
    static func rekey(_ fact: UsageLedgerFact, installationID: String) -> UsageLedgerFact {
        let namespace = String(CLILedgerText.sha256Hex("installation:\(installationID)").prefix(32))
        var copy = fact
        copy.installationID = installationID
        copy.sourceEventID = eventIDPrefix + namespace + ":"
            + CLILedgerText.sha256Hex("\(fact.measurementSource)|\(fact.periodGrain.rawValue)|\(fact.sourceEventID)")
        copy.sourceRevision = 0
        return copy
    }

    /// One project label for every bucket (desktop agent mode), summing the
    /// buckets that then share a key.
    static func relabelled(
        _ buckets: [CLILedgerBucketKey: CLILedgerBucketDelta],
        _ label: String
    ) -> [CLILedgerBucketKey: CLILedgerBucketDelta] {
        var result: [CLILedgerBucketKey: CLILedgerBucketDelta] = [:]
        for (key, delta) in buckets {
            let target = CLILedgerBucketKey(dayKey: key.dayKey, model: key.model, label: label)
            guard var sum = result[target] else {
                result[target] = delta
                continue
            }
            sum.input += delta.input
            sum.cacheRead += delta.cacheRead
            sum.cacheWrite += delta.cacheWrite
            sum.output += delta.output
            if let reasoning = delta.reasoning { sum.reasoning = (sum.reasoning ?? 0) + reasoning }
            sum.apiCalls += delta.apiCalls
            sum.toolCalls += delta.toolCalls
            if let active = delta.activeMs { sum.activeMs = (sum.activeMs ?? 0) + active }
            sum.longInput += delta.longInput
            sum.longCacheRead += delta.longCacheRead
            sum.longOutput += delta.longOutput
            sum.lastAtMs = max(sum.lastAtMs, delta.lastAtMs)
            result[target] = sum
        }
        return result
    }

    // MARK: Discovery

    /// `codex-archived_sessions/rollout-*.jsonl` (flat, as Codex keeps it),
    /// plus any `YYYY/MM/DD/` tree. Cursor ids are the FILE NAME's, like the
    /// lane's, so one rollout found twice is read once.
    static func codexFiles(_ root: URL) -> [CLILedgerSourceFile] {
        var files: [String: CLILedgerSourceFile] = [:]
        for file in CLILedgerDiscovery.codexFiles(sessionsRoot: root) { files[file.cursorID] = file }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names.sorted() where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
            let path = root.appendingPathComponent(name).path
            guard let thread = CLILedgerDiscovery.codexThreadIdentifier(fromFileName: name),
                  let stamp = CLILedgerDiscovery.regularFileStamp(path) else { continue }
            let cursor = CLILedgerDiscovery.cursorID(lane: .codexCLI, relativeKey: name)
            files[cursor] = CLILedgerSourceFile(
                lane: .codexCLI, path: path, cursorID: cursor, sessionID: thread, parentSessionID: nil,
                sizeBytes: stamp.size, modifiedMs: stamp.modifiedMs
            )
        }
        return files.values.sorted { $0.cursorID < $1.cursorID }
    }

    /// Every `.claude/projects` directory under `root` (bounded depth, no
    /// symlinks), read with the Claude lane's discovery.
    static func desktopAgentModeFiles(_ root: URL) -> [CLILedgerSourceFile] {
        var files: [CLILedgerSourceFile] = []
        for projects in projectsDirectories(under: root, depth: 0) {
            files += CLILedgerDiscovery.claudeFiles(projectsRoot: projects)
        }
        return files
    }

    private static func projectsDirectories(under directory: URL, depth: Int) -> [URL] {
        guard depth <= maximumSearchDepth else { return [] }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        var found: [URL] = []
        for name in names {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            if name == ".claude" {
                let projects = url.appendingPathComponent("projects", isDirectory: true)
                var projectsInfo = stat()
                if lstat(projects.path, &projectsInfo) == 0, (projectsInfo.st_mode & S_IFMT) == S_IFDIR {
                    found.append(projects)
                }
                continue
            }
            found += projectsDirectories(under: url, depth: depth + 1)
        }
        return found
    }

    // MARK: Driving it

    /// Imports `historyFolder` as `installationID`'s history. An unchanged
    /// input set (files and that machine's imported facts) is not re-read.
    public static func importFolder(
        _ historyFolder: URL,
        installationID: String,
        machineID: String,
        label: String,
        store: UsageLedgerStore,
        nowMs: Int64
    ) throws -> Outcome {
        let index = try store.importedMachineFactIndex(installationID: installationID)
        let stamp = inputStamp(historyFolder, index: index)
        let stampKey = inputsMetadataPrefix + installationID
        let current = try store.currentImportReceipt(
            sourceKind: receiptSourceKind, sourceIdentity: receiptIdentity(installationID: installationID)
        )
        if try store.metadataValue(forKey: stampKey) == stamp {
            return .unchanged
        }
        let plan = try plan(
            historyFolder: historyFolder, installationID: installationID, machineID: machineID,
            label: label, store: store
        )
        if plan.facts.isEmpty, current == nil {
            try store.writeMetadata(key: stampKey, value: stamp)
            return .skipped("nothing_to_import")
        }
        let outcome = try store.commitImportedMachine(
            installationID: installationID,
            machineID: machineID,
            label: label,
            contentDigest: plan.contentDigest,
            facts: plan.facts,
            eventIDPrefix: eventIDPrefix,
            receiptSourceKind: receiptSourceKind,
            receiptIdentity: receiptIdentity(installationID: installationID),
            labelIsAuthoritative: false,
            live: false,
            importedAtMs: nowMs
        )
        try store.writeMetadata(key: stampKey, value: stamp)
        switch outcome {
        case .unchanged: return .unchanged
        case .imported(let sequence, _, let count): return .imported(sequence: sequence, factCount: count, summary: plan.summary)
        }
    }

    /// Digest of what a plan reads: every file's path, size and modification
    /// time under the folder (bounded walk), the plan's versions, and that
    /// machine's imported fact keys.
    static func inputStamp(_ folder: URL, index: UsageLedgerStore.ImportedMachineFactIndex,
                           pricing: UsageLedgerPricingSnapshot = PricingProvenance.current) -> String {
        // #6: the price list prices every fact a plan writes, so a new list
        // re-plans the whole set from its files (an exact rebuild, Codex
        // long-context share included).
        var lines = [version, UsageLedgerLegacyCorrection.current.version, StatsCache.version, "facts:\(index.digest)",
                     "pricing:\(pricing.snapshotID)"]
        var stack: [(URL, Int)] = [(folder, 0)]
        var seen = 0
        while let (directory, depth) = stack.popLast(), seen < maximumFiles * 4 {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
            for name in names {
                seen += 1
                let url = directory.appendingPathComponent(name)
                var info = stat()
                guard lstat(url.path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR where depth < maximumSearchDepth + 4:
                    stack.append((url, depth + 1))
                case S_IFREG:
                    let modified = Int64(info.st_mtimespec.tv_sec) * 1000 + Int64(info.st_mtimespec.tv_nsec) / 1_000_000
                    lines.append("\(url.path.dropFirst(folder.path.count))|\(info.st_size)|\(modified)")
                default:
                    continue
                }
            }
        }
        return CLILedgerText.sha256Hex(lines.sorted().joined(separator: "\n"))
    }
}

// MARK: - Claude Code's stats cache

extension UsageLedgerMachineHistory {
    /// `~/.claude/stats-cache.json` as Claude Code wrote it through (at least)
    /// 2.1.144 — cache format `version` 1–3, no `dailyModelTokensVersion`.
    ///
    /// What those builds recorded (read from 2.1.144's own aggregation code;
    /// docs/USAGE-LEDGER.md "s128 — Another Mac's history"):
    /// * `dailyModelTokens[].tokensByModel[model]` = input + output tokens of
    ///   EVERY assistant JSONL LINE carrying `message.usage` (no `message.id`
    ///   de-duplication: the same per-line overcount as the old weekly
    ///   archive), main transcripts AND subagent files;
    /// * attributed to the UTC date of the SESSION'S FIRST entry, not of the
    ///   call;
    /// * `modelUsage[model]` = the same lines' lifetime input, output, cache
    ///   read and cache write — the only cache figures it has. Their per-model
    ///   in+out equals the per-model sum of the daily figures exactly (checked
    ///   here; a file that disagrees is not this shape and is refused).
    ///
    /// Each (day, model) becomes one day fact: the model's lifetime kinds are
    /// shared out over its days in proportion to that day's in+out, every kind
    /// is divided by the SAME measured per-line ÷ per-response factor the weekly
    /// archive uses (`UsageLedgerLegacyCorrection.current`), and the result is
    /// priced at today's registry rate for that model.
    ///
    /// Quality `lowerBound` (the figures are ALSO estimates — allocation and
    /// correction — but omission is the error that matters): those builds
    /// computed the cache incrementally and skipped every session that had
    /// started before the previous computation, so a multi-day session lost
    /// all its later usage; days before `firstSessionDate` hold only subagent
    /// files that outlived their session's transcript; and Claude Code's own
    /// per-session costs for the overlapping weeks run several times higher
    /// (docs/USAGE-LEDGER.md "s128 — Another Mac's history").
    public struct StatsCache: Equatable, Sendable {
        public static let version = "stats-cache-v1"

        public struct ModelUsage: Equatable, Sendable {
            public var input: Int64
            public var output: Int64
            public var cacheRead: Int64
            public var cacheWrite: Int64
        }

        public enum Refusal: String, Error, Equatable, Sendable {
            case unreadable
            case unsupportedVersion = "unsupported_version"
            case newerDailyFormat = "newer_daily_format"
            case malformed
            case dailyTotalsDisagree = "daily_totals_disagree"
        }

        /// (UTC session-start date, model) → input + output.
        public var daily: [String: [String: Int64]]
        public var models: [String: ModelUsage]

        public static func read(_ url: URL) -> Result<StatsCache, Refusal> {
            guard let data = UsageLedgerMachineImport.boundedRead(url, maximum: maximumStatsCacheBytes) else {
                return .failure(.unreadable)
            }
            return parse(data)
        }

        public static func parse(_ data: Data) -> Result<StatsCache, Refusal> {
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return .failure(.malformed)
            }
            guard let format = CLILedgerText.int64(object["version"]), (1...3).contains(format) else {
                return .failure(.unsupportedVersion)
            }
            // Later builds rebuild the daily figures with all four kinds per
            // call day; that is a different measurement.
            guard object["dailyModelTokensVersion"] == nil else { return .failure(.newerDailyFormat) }
            guard let days = object["dailyModelTokens"] as? [[String: Any]],
                  let usage = object["modelUsage"] as? [String: Any] else { return .failure(.malformed) }
            var daily: [String: [String: Int64]] = [:]
            for entry in days {
                guard let date = entry["date"] as? String, AccountingCalendar.isValidDayKey(date),
                      let byModel = entry["tokensByModel"] as? [String: Any] else { return .failure(.malformed) }
                for (rawModel, rawValue) in byModel {
                    guard let model = CLILedgerText.boundedIdentifier(rawModel),
                          let value = CLILedgerText.int64(rawValue), value >= 0 else { return .failure(.malformed) }
                    daily[date, default: [:]][model, default: 0] += value
                }
            }
            var models: [String: ModelUsage] = [:]
            for (rawModel, rawValue) in usage {
                guard let model = CLILedgerText.boundedIdentifier(rawModel),
                      let fields = rawValue as? [String: Any] else { return .failure(.malformed) }
                let kinds = ["inputTokens", "outputTokens", "cacheReadInputTokens", "cacheCreationInputTokens"]
                    .map { CLILedgerText.int64(fields[$0]) ?? 0 }
                guard kinds.allSatisfy({ $0 >= 0 }) else { return .failure(.malformed) }
                models[model] = ModelUsage(input: kinds[0], output: kinds[1], cacheRead: kinds[2], cacheWrite: kinds[3])
            }
            // The defining property of this shape: per model, the daily
            // figures are exactly that model's lifetime input + output.
            var dailyPerModel: [String: Int64] = [:]
            for byModel in daily.values {
                for (model, value) in byModel { dailyPerModel[model, default: 0] += value }
            }
            for (model, sum) in dailyPerModel where sum > 0 {
                guard let lifetime = models[model], lifetime.input + lifetime.output == sum else {
                    return .failure(.dailyTotalsDisagree)
                }
            }
            return .success(StatsCache(
                daily: daily,
                models: models
            ))
        }

        /// The day facts (pre-namespace), deterministic.
        public func facts(
            installationID: String,
            correction: UsageLedgerLegacyCorrection = .current,
            pricing: UsageLedgerPricingSnapshot = PricingProvenance.current
        ) throws -> [UsageLedgerFact] {
            var perModelTotal: [String: Int64] = [:]
            for byModel in daily.values {
                for (model, value) in byModel { perModelTotal[model, default: 0] += value }
            }
            func share(_ value: Int64, _ part: Int64, _ whole: Int64, _ factor: Double) -> Int64 {
                guard value > 0, part > 0, whole > 0, factor > 0 else { return 0 }
                return Int64((Double(value) * Double(part) / Double(whole) / factor).rounded())
            }
            var facts: [UsageLedgerFact] = []
            for day in daily.keys.sorted() {
                guard let dayStart = AccountingCalendar.date(fromDayKey: day), let byModel = daily[day] else { continue }
                let startMs = Int64((dayStart.timeIntervalSince1970 * 1000).rounded())
                for model in byModel.keys.sorted() {
                    guard let part = byModel[model], part > 0, let whole = perModelTotal[model],
                          let lifetime = models[model] else { continue }
                    var delta = CLILedgerBucketDelta()
                    delta.input = share(lifetime.input, part, whole, correction.input)
                    delta.output = share(lifetime.output, part, whole, correction.output)
                    delta.cacheRead = share(lifetime.cacheRead, part, whole, correction.cacheRead)
                    delta.cacheWrite = share(lifetime.cacheWrite, part, whole, correction.cacheWrite)
                    guard delta.totalTokens > 0 else { continue }
                    let amount = CLILedgerPlanner.apiEquivalent(lane: .claudeCode, model: model, delta: delta, pricing: pricing,
                                                                on: .day(day))
                    let money = amount.map { [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: $0)] } ?? []
                    let fact = UsageLedgerFact(
                        installationID: installationID,
                        measurementSource: MachineHistoryMeasurementSource.claudeStatsCache,
                        sourceEventID: "\(Self.version):\(day):\(model)",
                        sourceRevision: 0,
                        harness: .claudeCode,
                        provider: CLILedgerLane.claudeCode.provider,
                        model: model,
                        billingClass: .subscriptionIncluded,
                        quality: .lowerBound,
                        periodGrain: .day,
                        dayKey: day,
                        counts: UsageLedgerCounts(
                            totalTokens: delta.totalTokens,
                            inputTokens: delta.input,
                            cacheReadTokens: delta.cacheRead,
                            cacheWriteTokens: delta.cacheWrite,
                            outputTokens: delta.output
                        ),
                        money: money,
                        pricingSnapshotID: money.isEmpty ? nil : pricing.snapshotID,
                        sourceAtMs: startMs,
                        observedAtMs: startMs
                    )
                    try fact.validate()
                    facts.append(fact)
                }
            }
            return facts
        }
    }
}

// MARK: - Store seam

extension UsageLedgerStore {
    /// The keys of one imported machine's facts (its `peer-import-v1:`
    /// namespace — the dropped-folder or live copy of its own ledger), for the
    /// history guards.
    public struct ImportedMachineFactIndex: Equatable, Sendable {
        /// "<source>|<day>|<child session>" of every day fact with a session.
        public var daySessions: Set<String> = []
        /// Codex threads with any day fact.
        public var codexThreads: Set<String> = []
        /// Days with any Claude Code day fact.
        public var claudeCodeDays: Set<String> = []
        /// "<harness>|<ISO week>" with day facts / with week facts.
        public var weeksWithDays: Set<String> = []
        public var weeksWithTotals: Set<String> = []
        /// Digest of all of the above.
        public var digest: String = ""
    }

    func importedMachineFactIndex(installationID: String) throws -> ImportedMachineFactIndex {
        let prefix = UsageLedgerMachineImport.eventIDPrefix
        let upper = try Self.cursorIDPrefixUpperBound(prefix)
        var index = ImportedMachineFactIndex()
        var rows: [String] = []
        try withStatement(
            "SELECT measurement_source, period_grain, day_key, week_key, harness, child_session_id FROM usage_fact "
                + "WHERE installation_id = ? AND source_event_id >= ? AND source_event_id < ? LIMIT ?;"
        ) { statement in
            try self.bind(statement, 1, installationID)
            try self.bind(statement, 2, prefix)
            try self.bind(statement, 3, upper)
            try self.bindInt64(statement, 4, Int64(UsageLedgerMachineImport.maximumFacts + 1))
            while try self.stepRow(statement) {
                guard let source = self.columnText(statement, 0), let grain = self.columnText(statement, 1),
                      let harness = self.columnText(statement, 4) else { continue }
                let day = self.columnText(statement, 2)
                let week = self.columnText(statement, 3)
                let session = self.columnText(statement, 5)
                rows.append([source, grain, day ?? "-", week ?? "-", harness, session ?? "-"].joined(separator: "|"))
                if grain == UsageLedgerPeriodGrain.week.rawValue, let week {
                    index.weeksWithTotals.insert("\(harness)|\(week)")
                    continue
                }
                guard let day, let date = AccountingCalendar.date(fromDayKey: day) else { continue }
                index.weeksWithDays.insert("\(harness)|\(AccountingCalendar.weekKey(for: date))")
                if harness == UsageHarness.claudeCode.rawValue { index.claudeCodeDays.insert(day) }
                if let session {
                    index.daySessions.insert("\(source)|\(day)|\(session)")
                    if source == CLILedgerMeasurementSource.codexCLI { index.codexThreads.insert(session) }
                }
            }
        }
        guard rows.count <= UsageLedgerMachineImport.maximumFacts else {
            throw UsageLedgerError.limitTooLarge(rows.count)
        }
        index.digest = CLILedgerText.sha256Hex(rows.sorted().joined(separator: "\n"))
        return index
    }
}
