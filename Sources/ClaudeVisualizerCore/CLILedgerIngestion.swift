#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// MARK: - Lanes (s127)

/// The two CLI transcript lanes of the usage ledger: Claude Code session
/// transcripts and Codex CLI rollouts. Both are the owner's SUBSCRIPTIONS
/// (Claude Max through Claude Code, the ChatGPT login through Codex CLI), so
/// every fact is `subscriptionIncluded` and carries an API-price EQUIVALENT
/// (`subscriptionAPIEquivalent`), never spend.
public enum CLILedgerLane: String, CaseIterable, Sendable {
    case claudeCode
    case codexCLI

    public var measurementSource: String {
        switch self {
        case .claudeCode: return CLILedgerMeasurementSource.claudeCode
        case .codexCLI: return CLILedgerMeasurementSource.codexCLI
        }
    }

    /// `source_cursor.adapter_id` for this lane's per-file read positions.
    public var adapterID: String {
        switch self {
        case .claudeCode: return "claude-transcript-v1"
        case .codexCLI: return "codex-rollout-v1"
        }
    }

    public var harness: UsageHarness {
        switch self {
        case .claudeCode: return .claudeCode
        case .codexCLI: return .codexCLI
        }
    }

    /// The fact's provider dimension.
    public var provider: String {
        switch self {
        case .claudeCode: return "anthropic"
        case .codexCLI: return "openai"
        }
    }

    /// The `PricingProvenance` lane the API equivalent is priced from.
    var pricingProvider: String {
        switch self {
        case .claudeCode: return "claude"
        case .codexCLI: return "openAI"
        }
    }

    /// The legacy weekly archive lane that covers this harness's older weeks.
    public var legacyLane: UsageLedgerLegacyLane {
        switch self {
        case .claudeCode: return .claude
        case .codexCLI: return .codex
        }
    }
}

public enum CLILedgerMeasurementSource {
    /// Day facts from `~/.claude/projects/**` session + subagent transcripts.
    public static let claudeCode = "claude-code.transcript_usage.v1"
    /// Day facts from `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`.
    public static let codexCLI = "codex-cli.rollout_usage.v1"
    public static let all: [String] = [claudeCode, codexCLI]
}

/// The lane's own clock, deliberately separate from the scanner's 1s/3s paths.
public enum CLILedgerTiming {
    /// Bytes read per round, bounded to limit first-run work and memory.
    public static let roundByteBudget: Int64 = 32 * 1024 * 1024
    /// First round after launch: after the scanner's own bootstrap parse.
    public static let startDelayNanoseconds: UInt64 = 20_000_000_000
    /// Between rounds while a backlog remains (the first-run backfill).
    public static let backlogPauseNanoseconds: UInt64 = 1_000_000_000
    /// Between rounds once caught up.
    public static let idleIntervalNanoseconds: UInt64 = 30_000_000_000
}

public enum CLILedgerDimensions {
    /// A call whose model the transcript never named. Never priced.
    public static let unspecifiedModel = "unspecified"
}

// MARK: - Discovery

/// One transcript file, reduced to what the ledger may keep about it: an opaque
/// cursor id (a digest, never the path), the session identities the file
/// belongs to, and its size/modification stamp. The path is carried only so the
/// reader can open the file; it never reaches a fact, a cursor or a report.
public struct CLILedgerSourceFile: Equatable, Sendable {
    public let lane: CLILedgerLane
    public let path: String
    public let cursorID: String
    /// The session the usage belongs to (`child_session_id`): the Claude
    /// session id, a Claude subagent's agent id, or the Codex thread id.
    public let sessionID: String
    /// The delegating session (`parent_session_id`) for a Claude subagent; a
    /// Codex rollout names its parent inside the file (`session_meta`).
    public let parentSessionID: String?
    public let sizeBytes: Int64
    public let modifiedMs: Int64

    public init(
        lane: CLILedgerLane,
        path: String,
        cursorID: String,
        sessionID: String,
        parentSessionID: String?,
        sizeBytes: Int64,
        modifiedMs: Int64
    ) {
        self.lane = lane
        self.path = path
        self.cursorID = cursorID
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.sizeBytes = sizeBytes
        self.modifiedMs = modifiedMs
    }
}

public enum CLILedgerDiscovery {
    /// Claude Code: `<root>/<projDir>/<sessionId>.jsonl`, plus the session's
    /// subagents at `<sessionId>/subagents/agent-*.jsonl` and workflow agents at
    /// `<sessionId>/subagents/workflows/*/agent-*.jsonl`. Bounded directory
    /// listings only (no recursive walk of arbitrary trees).
    public static func claudeFiles(projectsRoot: URL) -> [CLILedgerSourceFile] {
        var files: [CLILedgerSourceFile] = []
        for projectDir in directories(in: projectsRoot) {
            let projectName = projectDir.lastPathComponent
            for entry in entries(in: projectDir) {
                let name = entry.lastPathComponent
                if name.hasSuffix(".jsonl") {
                    let sessionID = String(name.dropLast(".jsonl".count))
                    if let file = sourceFile(
                        lane: .claudeCode, url: entry, relativeKey: "\(projectName)/\(name)",
                        sessionID: sessionID, parentSessionID: nil
                    ) {
                        files.append(file)
                    }
                    continue
                }
                guard isDirectory(entry) else { continue }
                let sessionID = name
                let subagents = entry.appendingPathComponent("subagents", isDirectory: true)
                for agent in entries(in: subagents) {
                    let agentName = agent.lastPathComponent
                    if let agentID = agentIdentifier(fromFileName: agentName),
                       let file = sourceFile(
                           lane: .claudeCode, url: agent,
                           relativeKey: "\(projectName)/\(sessionID)/subagents/\(agentName)",
                           sessionID: agentID, parentSessionID: sessionID
                       ) {
                        files.append(file)
                    }
                }
                let workflows = subagents.appendingPathComponent("workflows", isDirectory: true)
                for workflow in directories(in: workflows) {
                    for agent in entries(in: workflow) {
                        let agentName = agent.lastPathComponent
                        if let agentID = agentIdentifier(fromFileName: agentName),
                           let file = sourceFile(
                               lane: .claudeCode, url: agent,
                               relativeKey: "\(projectName)/\(sessionID)/workflows/\(workflow.lastPathComponent)/\(agentName)",
                               sessionID: agentID, parentSessionID: sessionID
                           ) {
                            files.append(file)
                        }
                    }
                }
            }
        }
        return files
    }

    /// Codex CLI: `<root>/YYYY/MM/DD/rollout-*.jsonl`. The cursor id is derived
    /// from the rollout FILE NAME only, so a rollout that Codex moves between
    /// directories keeps its read position instead of being counted twice.
    public static func codexFiles(sessionsRoot: URL) -> [CLILedgerSourceFile] {
        var files: [CLILedgerSourceFile] = []
        // archived_sessions is flat in Codex; active sessions are date-nested.
        for entry in entries(in: sessionsRoot) {
            let name = entry.lastPathComponent
            if name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
               let thread = codexThreadIdentifier(fromFileName: name),
               let file = sourceFile(lane: .codexCLI, url: entry, relativeKey: name, sessionID: thread, parentSessionID: nil) {
                files.append(file)
            }
        }
        for year in directories(in: sessionsRoot) {
            for month in directories(in: year) {
                for day in directories(in: month) {
                    for entry in entries(in: day) {
                        let name = entry.lastPathComponent
                        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
                              let threadID = codexThreadIdentifier(fromFileName: name),
                              let file = sourceFile(
                                  lane: .codexCLI, url: entry, relativeKey: name,
                                  sessionID: threadID, parentSessionID: nil
                              ) else { continue }
                        files.append(file)
                    }
                }
            }
        }
        return files
    }

    /// `agent-<id>.jsonl` → `<id>`.
    static func agentIdentifier(fromFileName name: String) -> String? {
        guard name.hasPrefix("agent-"), name.hasSuffix(".jsonl") else { return nil }
        let id = String(name.dropFirst("agent-".count).dropLast(".jsonl".count))
        return CLILedgerText.boundedIdentifier(id)
    }

    /// `rollout-<timestamp>-<uuid>.jsonl` → `<uuid>` (the Codex thread id).
    static func codexThreadIdentifier(fromFileName name: String) -> String? {
        let stem = String(name.dropLast(".jsonl".count))
        guard stem.count > 36 else { return nil }
        let id = String(stem.suffix(36))
        guard id.split(separator: "-").count == 5 else { return nil }
        return CLILedgerText.boundedIdentifier(id)
    }

    static func cursorID(lane: CLILedgerLane, relativeKey: String) -> String {
        let prefix = lane == .claudeCode ? "cc-" : "cx-"
        return prefix + CLILedgerText.sha256Hex("\(lane.rawValue)|\(relativeKey)")
    }

    private static func sourceFile(
        lane: CLILedgerLane,
        url: URL,
        relativeKey: String,
        sessionID: String,
        parentSessionID: String?
    ) -> CLILedgerSourceFile? {
        guard let sessionID = CLILedgerText.boundedIdentifier(sessionID),
              let stamp = regularFileStamp(url.path) else { return nil }
        return CLILedgerSourceFile(
            lane: lane,
            path: url.path,
            cursorID: cursorID(lane: lane, relativeKey: relativeKey),
            sessionID: sessionID,
            parentSessionID: parentSessionID.flatMap(CLILedgerText.boundedIdentifier),
            sizeBytes: stamp.size,
            modifiedMs: stamp.modifiedMs
        )
    }

    /// Size and modification stamp of a REGULAR file (symlinks and anything
    /// else are skipped), from one `lstat`.
    static func regularFileStamp(_ path: String) -> (size: Int64, modifiedMs: Int64)? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let modifiedMs = Int64(info.st_mtimespec.tv_sec) * 1000 + Int64(info.st_mtimespec.tv_nsec) / 1_000_000
        return (Int64(info.st_size), max(0, modifiedMs))
    }

    private static func entries(in directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
    }

    private static func directories(in directory: URL) -> [URL] {
        entries(in: directory).filter(isDirectory)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
}

// MARK: - Coverage against the weekly archive

/// Which transcript days are REPRESENTED BY A WEEKLY TOTAL instead of by day
/// facts.
///
/// Claude Code deletes transcripts whose last write is older than its cleanup
/// period, so the transcripts still on disk cover every day from shortly after
/// the oldest surviving file's modification day — and only a few long-lived
/// sessions before that. Before that point the legacy weekly archive
/// (`weekly-reports/*.json`) is the complete record. Letting a handful of
/// surviving pre-cutoff day facts stand would make the report prefer them over
/// the weekly total that actually covers the week (a week is read from its day
/// facts OR its weekly total, never both), so the importer does not write day
/// facts for a week that (a) has a non-empty legacy weekly total, (b) began
/// before transcript coverage was complete and (c) has no day fact of this
/// lane yet. Such a week is reported from its weekly total alone. A week that
/// already has a day fact is reported from its days, so its transcripts are
/// read in full (#143: a week saved at rollover after part of it was read).
/// Only an archive written before the ledger read transcripts can stand in: a
/// week saved by a build whose ledger reads them itself
/// (`CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger`) never enters
/// `legacyWeekKeys`, so its transcripts in every root are read as usual.
public struct CLILedgerCoverage: Equatable, Sendable {
    /// First accounting day from which every session's transcript survives.
    public let completeFromDayKey: String?
    /// ISO weeks with a non-empty legacy weekly total for this lane.
    public let legacyWeekKeys: Set<String>

    public init(completeFromDayKey: String?, legacyWeekKeys: Set<String>) {
        self.completeFromDayKey = completeFromDayKey
        self.legacyWeekKeys = legacyWeekKeys
    }

    public static let everything = CLILedgerCoverage(completeFromDayKey: nil, legacyWeekKeys: [])

    /// The day AFTER the oldest surviving transcript's last write: a session
    /// that ran on that very day may have been written earlier the same day and
    /// deleted, so only the next day is provably complete.
    public static func completeFromDayKey(oldestModifiedMs: Int64?) -> String? {
        guard let oldestModifiedMs else { return nil }
        let day = AccountingCalendar.dayKey(forMs: oldestModifiedMs)
        return AccountingCalendar.dayKey(day, shiftedByDays: 1)
    }

    /// True when `dayKey`'s usage belongs to its week's legacy weekly total.
    public func isRepresentedByWeeklyTotal(dayKey: String) -> Bool {
        guard let completeFromDayKey, let date = AccountingCalendar.date(fromDayKey: dayKey) else { return false }
        let week = AccountingCalendar.weekKey(for: date)
        guard legacyWeekKeys.contains(week),
              let span = UsageLedgerWeekSpan(weekKey: week) else { return false }
        return span.firstDayKey < completeFromDayKey
    }
}

// MARK: - Reading

/// One (day, model, project) bucket of a single file's usage.
public struct CLILedgerBucketKey: Hashable, Sendable {
    public let dayKey: String
    public let model: String
    /// Shipped bucket/cursor identity: retain the ORIGINAL folder basename.
    public let label: String?
    /// Attribution only; never changes bucket equality or source event IDs.
    public var projectID: String? = nil

    public init(dayKey: String, model: String, label: String?, projectID: String? = nil) {
        self.dayKey = dayKey; self.model = model; self.label = label; self.projectID = projectID
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.dayKey == rhs.dayKey && lhs.model == rhs.model && lhs.label == rhs.label
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(dayKey); hasher.combine(model); hasher.combine(label)
    }
}

/// Round 4: one bucket's usage within one UTC hour (the hourly table).
public struct CLILedgerHourBucketKey: Hashable, Sendable {
    public let bucket: CLILedgerBucketKey
    public let utcHour: Int64
}

/// What one read measured for one bucket. Token columns follow the ledger's
/// canonical split (input EXCLUDES cache reads/writes); `long*` is the part of
/// Codex usage above the model's long-context threshold, priced at the
/// published multipliers.
public struct CLILedgerBucketDelta: Equatable, Sendable {
    public var input: Int64 = 0
    public var cacheRead: Int64 = 0
    public var cacheWrite: Int64 = 0
    public var output: Int64 = 0
    /// Diagnostic only (Claude thinking / Codex reasoning tokens are already
    /// inside `output`): never summed into a total and never priced.
    public var reasoning: Int64?
    public var apiCalls: Int64 = 0
    public var toolCalls: Int64 = 0
    /// Nil when the transcript recorded no duration for this bucket.
    public var activeMs: Int64?
    public var longInput: Int64 = 0
    public var longCacheRead: Int64 = 0
    public var longOutput: Int64 = 0
    public var lastAtMs: Int64 = 0

    public var totalTokens: Int64 { input + cacheRead + cacheWrite + output }

    var hasEvidence: Bool {
        totalTokens > 0 || apiCalls > 0 || toolCalls > 0 || (activeMs ?? 0) > 0
    }
}

/// The result of reading one file from its stored position.
public struct CLILedgerFileRead: Equatable, Sendable {
    public var buckets: [CLILedgerBucketKey: CLILedgerBucketDelta]
    /// Round 4: the same usage split by the hour each part happened in.
    public var hours: [CLILedgerHourBucketKey: CLILedgerBucketDelta] = [:]
    public var position: UsageLedgerTranscriptPosition
    public var basis: UsageLedgerCursorBasis
    /// Bytes consumed (complete lines only).
    public var bytesConsumed: Int64
    /// True when the read stopped at the end of the file rather than at the
    /// byte budget.
    public var reachedEnd: Bool
    public var malformedLines: Int
    /// Usage events left to the legacy weekly total (see `CLILedgerCoverage`).
    public var eventsCoveredByWeeklyTotal: Int
    var launchedByT3 = false
}

/// Line-level readers for the two transcript shapes. Reads are CHUNKED
/// (`JSONLChunkReader`, 4 MB per read, an autorelease pool per chunk): a whole-
/// file read of a 100+ MB transcript is exactly the F-111 launch-peak failure.
/// Lines are pre-filtered on raw bytes, so only the few line kinds that carry
/// usage are ever JSON-decoded.
public enum CLILedgerReader {
    /// Reads `file` from `position` (nil = from byte 0) for at most
    /// `byteBudget` bytes, stopping on a chunk boundary but consuming only
    /// COMPLETE lines. `emitUsage: false` rebuilds the carried context without
    /// measuring anything (used to rebaseline a rewritten file).
    public static func read(
        file: CLILedgerSourceFile,
        from position: UsageLedgerTranscriptPosition?,
        basis: UsageLedgerCursorBasis,
        byteBudget: Int64,
        coverage: CLILedgerCoverage,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current,
        emitUsage: Bool = true,
        chunkBytes: Int = JSONLChunkReader.defaultChunkBytes,
        isCancelled: () -> Bool = { false }
    ) -> CLILedgerFileRead? {
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return nil }
        defer { try? handle.close() }
        let start = position?.byteOffset ?? 0
        guard start >= 0, start <= file.sizeBytes else { return nil }
        do {
            try handle.seek(toOffset: UInt64(start))
        } catch {
            return nil
        }

        var state: LineState
        switch file.lane {
        case .claudeCode:
            state = .claude(ClaudeState(position: position, basis: basis))
        case .codexCLI:
            state = .codex(CodexState(position: position, basis: basis))
        }
        var sink = Sink(coverage: coverage, emitUsage: emitUsage, session: file.sessionID)

        var pending = Data()
        var consumed: Int64 = 0
        var readBytes: Int64 = 0
        var reachedEnd = true
        let budget = max(1, byteBudget)
        let available = file.sizeBytes - start
        JSONLChunkReader.forEachChunk(handle, chunkBytes: chunkBytes, maximumBytes: Int(available),
                                      isCancelled: isCancelled) { chunk in
            readBytes += Int64(chunk.count)
            // A long record can span many chunks. Search each chunk once,
            // and advance the durable cursor only past complete records.
            JSONLChunkReader.forEachLine(in: chunk, pending: &pending) { line in
                state.process(line: line, sink: &sink, pricing: pricing)
                consumed += Int64(line.count) + 1
            }
            // Stop on the budget only once a complete line was consumed: a
            // line longer than the budget must still make progress.
            if readBytes >= budget, consumed > 0 {
                reachedEnd = false
                return false
            }
            return true
        }
        // A cancellation or a concurrent truncation leaves the cursor
        // untouched, including for lines longer than the round budget.
        if reachedEnd, readBytes != available { return nil }
        let newOffset = start + consumed
        if !reachedEnd, newOffset >= file.sizeBytes { reachedEnd = true }
        var carried = state.carry
        carried.byteOffset = newOffset
        // The stamp says which file state this position is CURRENT for. A read
        // that stopped on its byte budget is current only for the prefix it
        // accounted for, so it records that prefix's end (never the file's
        // real size): the file keeps reading as changed until it is caught up.
        carried.sourceSizeBytes = reachedEnd ? file.sizeBytes : newOffset
        carried.sourceModifiedMs = file.modifiedMs
        return CLILedgerFileRead(
            buckets: sink.buckets,
            hours: sink.hours,
            position: carried,
            basis: state.basis,
            bytesConsumed: consumed,
            reachedEnd: reachedEnd,
            malformedLines: sink.malformedLines,
            eventsCoveredByWeeklyTotal: sink.coveredEvents,
            launchedByT3: sink.launchedByT3
        )
    }

    // MARK: Shared sink

    struct Sink {
        let coverage: CLILedgerCoverage
        let emitUsage: Bool
        var buckets: [CLILedgerBucketKey: CLILedgerBucketDelta] = [:]
        var hours: [CLILedgerHourBucketKey: CLILedgerBucketDelta] = [:]
        var malformedLines = 0
        var coveredEvents = 0
        private var coveredDays: [String: Bool] = [:]

        let session: String
        var launchedByT3 = false

        init(coverage: CLILedgerCoverage, emitUsage: Bool, session: String) {
            self.session = session
            self.coverage = coverage
            self.emitUsage = emitUsage
        }

        /// Applies `change` to the bucket unless the day belongs to a weekly
        /// total (or this read only rebuilds context). `hourAtMs` is the
        /// instant that decided the bucket's day (a response's first line);
        /// the same change lands in that hour (round 4).
        mutating func add(_ key: CLILedgerBucketKey, atMs: Int64, hourAtMs: Int64? = nil,
                          _ change: (inout CLILedgerBucketDelta) -> Void) {
            guard emitUsage else { return }
            let covered: Bool
            if let memo = coveredDays[key.dayKey] {
                covered = memo
            } else {
                covered = coverage.isRepresentedByWeeklyTotal(dayKey: key.dayKey)
                coveredDays[key.dayKey] = covered
            }
            guard !covered else {
                coveredEvents += 1
                return
            }
            // Bucket equality ignores the project: a bucket first met without
            // one (a resumed read's carried response) takes the first project
            // a later line of it resolves (#168).
            if key.projectID != nil, let index = buckets.index(forKey: key), buckets[index].key.projectID == nil {
                let value = buckets.remove(at: index).value
                buckets[key] = value
            }
            var delta = buckets[key] ?? CLILedgerBucketDelta()
            change(&delta)
            delta.lastAtMs = max(delta.lastAtMs, atMs)
            buckets[key] = delta
            let hourKey = CLILedgerHourBucketKey(bucket: key, utcHour: UsageLedgerHourly.utcHour(ms: hourAtMs ?? atMs))
            var hour = hours[hourKey] ?? CLILedgerBucketDelta()
            change(&hour)
            hours[hourKey] = hour
        }
    }

    enum LineState {
        case claude(ClaudeState)
        case codex(CodexState)

        mutating func process(line: Data, sink: inout Sink, pricing: UsageLedgerPricingSnapshot) {
            switch self {
            case .claude(var state):
                state.process(line: line, sink: &sink)
                self = .claude(state)
            case .codex(var state):
                state.process(line: line, sink: &sink, pricing: pricing)
                self = .codex(state)
            }
        }

        var carry: UsageLedgerTranscriptPosition {
            switch self {
            case .claude(let state): return state.carryPosition
            case .codex(let state): return state.carryPosition
            }
        }

        var basis: UsageLedgerCursorBasis {
            switch self {
            case .claude(let state): return state.carryBasis
            case .codex(let state): return state.carryBasis
            }
        }
    }

    // MARK: Claude Code

    /// Claude Code streams each content block of ONE API response as its own
    /// JSONL line, and every one of those lines repeats `message.usage` — the
    /// early lines with a partial `output_tokens`, the last with the final
    /// count. One response is therefore counted ONCE, at the largest value
    /// each counter reaches across its lines (the extra output of a later line
    /// is added to the bucket the response was first counted in). Counting
    /// every line roughly doubles the total; the rule lives in
    /// `ClaudeResponseUsage` and the app's own parsers use it too (s127).
    struct ClaudeState {
        struct Counted: Equatable {
            var input: Int64
            var cacheWrite: Int64
            var cacheRead: Int64
            var output: Int64
            var reasoning: Int64?
            var bucket: CLILedgerBucketKey
            var atMs: Int64
        }

        /// The last counted response, carried across reads (the duplicates of
        /// one response are adjacent, so the last one is all a resumed read
        /// can meet again).
        var carriedKey: String?
        var carried: Counted?
        /// Every response seen in THIS read.
        var seen: [String: Counted] = [:]
        /// The model of the latest response: `turn_duration` lines name none.
        var lastModel: String?

        init(position: UsageLedgerTranscriptPosition?, basis: UsageLedgerCursorBasis) {
            lastModel = position?.carryModel
            if let key = position?.carryIdentity, let model = position?.carryModel,
               let atMs = position?.carryAtMs {
                carriedKey = key
                carried = Counted(
                    input: basis.inputTokens ?? 0,
                    cacheWrite: basis.cacheWriteTokens ?? 0,
                    cacheRead: basis.cacheReadTokens ?? 0,
                    output: basis.outputTokens ?? 0,
                    reasoning: basis.reasoningTokens,
                    bucket: CLILedgerBucketKey(
                        dayKey: AccountingCalendar.dayKey(forMs: atMs),
                        model: model,
                        label: position?.carryLabel,
                        // #168: the carried label is a folder's base name, never
                        // a project. The line's own cwd, else the stored fact,
                        // decides.
                        projectID: nil
                    ),
                    atMs: atMs
                )
            }
        }

        // JSON permits whitespace on either side of the colon. This is
        // only a fast reject. The decoded top-level type decides below.
        static let assistantMarker = Data("\"assistant\"".utf8)
        static let t3Marker = Data("\"t3-code\"".utf8)
        static let durationMarker = Data("\"turn_duration\"".utf8)

        mutating func process(line: Data, sink: inout Sink) {
            let isAssistant = line.range(of: Self.assistantMarker) != nil
            guard isAssistant || line.range(of: Self.durationMarker) != nil ||
                (!sink.launchedByT3 && line.range(of: Self.t3Marker) != nil) else { return }
            guard let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                sink.malformedLines += 1
                return
            }
            let type = json["type"] as? String
            if !sink.launchedByT3, CLISessionLauncher.isT3(json, lane: .claudeCode, session: sink.session) {
                sink.launchedByT3 = true
            }
            guard type == "assistant" || (type == "system" && json["subtype"] as? String == "turn_duration"),
                  let atMs = CLILedgerText.timestampMs(json["timestamp"]) else { return }
            let label = (json["cwd"] as? String).flatMap(PathFormatting.projectLabel(fromWorkingDirectory:))
            // #200: dated by the line, so an old transcript read late is not
            // filed under a repository its folder joined later.
            let project = UsageProjectResolver.shared.projectID(forSessionDirectory: json["cwd"] as? String, at: atMs)

            if type == "system" {
                guard let duration = CLILedgerText.int64(json["durationMs"]), duration > 0 else { return }
                let key = CLILedgerBucketKey(
                    dayKey: AccountingCalendar.dayKey(forMs: atMs),
                    model: lastModel ?? CLILedgerDimensions.unspecifiedModel,
                    label: label,
                    projectID: project
                )
                sink.add(key, atMs: atMs) { $0.activeMs = ($0.activeMs ?? 0) + duration }
                return
            }

            guard let message = json["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let input = CLILedgerText.int64(usage["input_tokens"]) else { return }
            let rawModel = (message["model"] as? String) ?? ""
            // Claude Code's own synthetic placeholder is not an API call.
            guard rawModel != "<synthetic>" else { return }
            let model = CLILedgerText.boundedIdentifier(rawModel) ?? CLILedgerDimensions.unspecifiedModel
            lastModel = model

            let cacheWrite = CLILedgerText.int64(usage["cache_creation_input_tokens"]) ?? 0
            let cacheRead = CLILedgerText.int64(usage["cache_read_input_tokens"]) ?? 0
            let output = CLILedgerText.int64(usage["output_tokens"]) ?? 0
            let reasoning = (usage["output_tokens_details"] as? [String: Any])
                .flatMap { CLILedgerText.int64($0["thinking_tokens"]) }
            var toolUses: Int64 = 0
            if let content = message["content"] as? [[String: Any]] {
                toolUses = Int64(content.filter { $0["type"] as? String == "tool_use" }.count)
            }

            let responseID = ClaudeResponseUsage.responseIdentity(message: message, entry: json)
            let key = responseID.map { "m" + String(CLILedgerText.sha256Hex($0).prefix(40)) }

            if let key, var prior = (key == carriedKey ? carried : nil) ?? seen[key] {
                // Another line of an already-counted response: add only what
                // it grew by, to the bucket it was first counted in. The
                // growth rule is shared with the app's own parsers.
                let step = ClaudeResponseUsage.Counters.growth(
                    from: .init(input: prior.input, cacheWrite: prior.cacheWrite, cacheRead: prior.cacheRead,
                                output: prior.output, reasoning: prior.reasoning),
                    to: .init(input: input, cacheWrite: cacheWrite, cacheRead: cacheRead,
                              output: output, reasoning: reasoning)
                )
                let delta = step.delta
                prior.input = step.merged.input
                prior.cacheWrite = step.merged.cacheWrite
                prior.cacheRead = step.merged.cacheRead
                prior.output = step.merged.output
                prior.reasoning = step.merged.reasoning
                if prior.bucket.projectID == nil { prior.bucket.projectID = project }
                sink.add(prior.bucket, atMs: atMs, hourAtMs: prior.atMs) { bucket in
                    bucket.input += delta.input
                    bucket.cacheWrite += delta.cacheWrite
                    bucket.cacheRead += delta.cacheRead
                    bucket.output += delta.output
                    if let grown = delta.reasoning, grown > 0 { bucket.reasoning = (bucket.reasoning ?? 0) + grown }
                    bucket.toolCalls += toolUses
                }
                seen[key] = prior
                carriedKey = key
                carried = prior
                return
            }

            let bucket = CLILedgerBucketKey(
                dayKey: AccountingCalendar.dayKey(forMs: atMs),
                model: model,
                label: label,
                projectID: project
            )
            let counted = Counted(
                input: input, cacheWrite: cacheWrite, cacheRead: cacheRead, output: output,
                reasoning: reasoning, bucket: bucket, atMs: atMs
            )
            sink.add(bucket, atMs: atMs) { delta in
                delta.input += input
                delta.cacheWrite += cacheWrite
                delta.cacheRead += cacheRead
                delta.output += output
                if let reasoning { delta.reasoning = (delta.reasoning ?? 0) + reasoning }
                delta.apiCalls += 1
                delta.toolCalls += toolUses
            }
            if let key {
                seen[key] = counted
                carriedKey = key
                carried = counted
            } else {
                carriedKey = nil
                carried = nil
            }
        }

        var carryPosition: UsageLedgerTranscriptPosition {
            UsageLedgerTranscriptPosition(
                byteOffset: 0,
                sourceSizeBytes: 0,
                sourceModifiedMs: 0,
                carryIdentity: carried == nil ? nil : carriedKey,
                carryModel: carried?.bucket.model ?? lastModel,
                carryLabel: carried?.bucket.label,
                carryAtMs: carried?.atMs
            )
        }

        var carryBasis: UsageLedgerCursorBasis {
            guard let carried else { return UsageLedgerCursorBasis() }
            return UsageLedgerCursorBasis(
                inputTokens: carried.input,
                outputTokens: carried.output,
                cacheReadTokens: carried.cacheRead,
                cacheWriteTokens: carried.cacheWrite,
                reasoningTokens: carried.reasoning
            )
        }
    }

    // MARK: Codex CLI

    /// Codex logs CUMULATIVE totals in `token_count` events; a call's usage is
    /// the growth of `total_token_usage` since the previous event (repeated
    /// events with unchanged totals add nothing). The previous totals, the
    /// model and project in force and the rollout's parent thread are carried
    /// across reads in the cursor.
    struct CodexState {
        var totalInput: Int64
        var totalCached: Int64
        var totalOutput: Int64
        var totalReasoning: Int64
        var total: Int64
        var model: String?
        var label: String?
        var project: String?
        var parentThread: String?

        init(position: UsageLedgerTranscriptPosition?, basis: UsageLedgerCursorBasis) {
            totalInput = basis.inputTokens ?? 0
            totalCached = basis.cacheReadTokens ?? 0
            totalOutput = basis.outputTokens ?? 0
            totalReasoning = basis.reasoningTokens ?? 0
            total = basis.totalTokens ?? 0
            model = position?.carryModel
            label = position?.carryLabel
            // #168: as for Claude Code, a base name alone is no project; the
            // next turn_context's cwd, else the stored fact, decides.
            project = nil
            parentThread = position?.carryIdentity
        }

        static let tokenCountMarker = Data("\"token_count\"".utf8)
        static let turnContextMarker = Data("\"turn_context\"".utf8)
        static let sessionMetaMarker = Data("\"session_meta\"".utf8)
        static let taskCompleteMarker = Data("\"task_complete\"".utf8)
        /// Model-issued tool calls (`response_item` payload types). The closing
        /// quote keeps each `*_output` item from matching.
        static let toolCallTypes: Set<String> = [
            "function_call", "custom_tool_call", "local_shell_call", "web_search_call", "tool_search_call",
        ]
        static let toolCallMarkers: [Data] = toolCallTypes.map { Data("\"type\":\"\($0)\"".utf8) }

        /// #200: a `session_meta` or `turn_context` line's time: its own, else
        /// its payload's.
        static func lineTime(_ json: [String: Any], _ payload: [String: Any]) -> Int64? {
            CLILedgerText.timestampMs(json["timestamp"]) ?? CLILedgerText.timestampMs(payload["timestamp"])
        }

        mutating func process(line: Data, sink: inout Sink, pricing: UsageLedgerPricingSnapshot) {
            let isTokenCount = line.range(of: Self.tokenCountMarker) != nil
            let isContext = !isTokenCount && line.range(of: Self.turnContextMarker) != nil
            let isMeta = !isTokenCount && !isContext && line.range(of: Self.sessionMetaMarker) != nil
            let isComplete = !isTokenCount && line.range(of: Self.taskCompleteMarker) != nil
            let isTool = !isTokenCount && !isContext && !isMeta && !isComplete
                && Self.toolCallMarkers.contains { line.range(of: $0) != nil }
            guard isTokenCount || isContext || isMeta || isComplete || isTool else { return }
            guard let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                sink.malformedLines += 1
                return
            }
            let type = json["type"] as? String
            let payload = json["payload"] as? [String: Any] ?? [:]
            let payloadType = payload["type"] as? String

            switch type {
            case "session_meta":
                if CLISessionLauncher.isT3(json, lane: .codexCLI, session: sink.session) { sink.launchedByT3 = true }
                if let cwd = payload["cwd"] as? String {
                    label = PathFormatting.projectLabel(fromWorkingDirectory: cwd)
                    // #200: dated by the line (see the Claude Code reader).
                    project = UsageProjectResolver.shared.projectID(forSessionDirectory: cwd, at: Self.lineTime(json, payload))
                }
                let parent = (payload["parent_thread_id"] as? String)
                    ?? (((payload["source"] as? [String: Any])?["subagent"] as? [String: Any])?["thread_spawn"]
                        as? [String: Any])?["parent_thread_id"] as? String
                if let parent, let bounded = CLILedgerText.boundedIdentifier(parent),
                   bounded.count <= UsageLedgerTranscriptPosition.maximumCarryIdentityLength {
                    parentThread = bounded
                }
                if let value = payload["model"] as? String { model = CLILedgerText.boundedIdentifier(value) ?? model }
                return
            case "turn_context":
                if let value = payload["model"] as? String { model = CLILedgerText.boundedIdentifier(value) ?? model }
                if let cwd = payload["cwd"] as? String {
                    label = PathFormatting.projectLabel(fromWorkingDirectory: cwd) ?? label
                    project = UsageProjectResolver.shared.projectID(forSessionDirectory: cwd, at: Self.lineTime(json, payload)) ?? project
                }
                return
            default:
                break
            }
            guard let atMs = CLILedgerText.timestampMs(json["timestamp"]) else { return }
            let key = CLILedgerBucketKey(
                dayKey: AccountingCalendar.dayKey(forMs: atMs),
                model: model ?? CLILedgerDimensions.unspecifiedModel,
                label: label,
                projectID: project
            )

            if type == "response_item", let payloadType, Self.toolCallTypes.contains(payloadType) {
                sink.add(key, atMs: atMs) { $0.toolCalls += 1 }
                return
            }
            guard type == "event_msg" else { return }
            if payloadType == "task_complete" {
                guard let duration = CLILedgerText.int64(payload["duration_ms"]), duration > 0 else { return }
                sink.add(key, atMs: atMs) { $0.activeMs = ($0.activeMs ?? 0) + duration }
                return
            }
            guard payloadType == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let usage = info["total_token_usage"] as? [String: Any] else { return }
            // A missing field keeps its previous total (the app reducer's rule),
            // and each delta is floored at zero: a counter that went backwards
            // is a reset, whose next growth is what counts.
            let newInput = CLILedgerText.int64(usage["input_tokens"]) ?? totalInput
            let newCached = CLILedgerText.int64(usage["cached_input_tokens"]) ?? totalCached
            let newOutput = CLILedgerText.int64(usage["output_tokens"]) ?? totalOutput
            let newReasoning = CLILedgerText.int64(usage["reasoning_output_tokens"]) ?? totalReasoning
            let newTotal = CLILedgerText.int64(usage["total_tokens"]) ?? total
            let dInput = max(0, newInput - totalInput)
            let dCached = min(dInput, max(0, newCached - totalCached))
            let dOutput = max(0, newOutput - totalOutput)
            let dReasoning = max(0, newReasoning - totalReasoning)
            totalInput = newInput
            totalCached = newCached
            totalOutput = newOutput
            totalReasoning = newReasoning
            total = newTotal
            guard dInput + dOutput > 0 else { return }

            // The long-context rule prices a whole call at the multiplier once
            // its input passes the threshold (the app's `CodexModelPricing`
            // rule, applied to the same per-event delta).
            var isLong = false
            if key.model != CLILedgerDimensions.unspecifiedModel,
               let row = pricing.entry(provider: CLILedgerLane.codexCLI.pricingProvider, model: key.model),
               let threshold = row.longContextThresholdTokens {
                isLong = dInput > threshold
            }
            sink.add(key, atMs: atMs) { delta in
                delta.input += dInput - dCached
                delta.cacheRead += dCached
                delta.output += dOutput
                if dReasoning > 0 { delta.reasoning = (delta.reasoning ?? 0) + dReasoning }
                delta.apiCalls += 1
                if isLong {
                    delta.longInput += dInput - dCached
                    delta.longCacheRead += dCached
                    delta.longOutput += dOutput
                }
            }
        }

        var carryPosition: UsageLedgerTranscriptPosition {
            UsageLedgerTranscriptPosition(
                byteOffset: 0,
                sourceSizeBytes: 0,
                sourceModifiedMs: 0,
                carryIdentity: parentThread,
                carryModel: model,
                carryLabel: label
            )
        }

        var carryBasis: UsageLedgerCursorBasis {
            UsageLedgerCursorBasis(
                totalTokens: total,
                inputTokens: totalInput,
                outputTokens: totalOutput,
                cacheReadTokens: totalCached,
                reasoningTokens: totalReasoning
            )
        }
    }
}

// MARK: - Planning

public enum CLILedgerPlanner {
    /// The day fact identity of one (lane, session, day, model, project) bucket.
    /// The components are length-prefixed and digested, so no raw id or
    /// project name is the key's only content.
    public static func eventID(
        lane: CLILedgerLane,
        installationID: String,
        parentSessionID: String?,
        sessionID: String,
        key: CLILedgerBucketKey
    ) -> String {
        let components = [
            lane.rawValue, installationID, parentSessionID ?? "-", sessionID,
            key.dayKey, key.model, key.label ?? "-",
        ]
        var material = ""
        for (index, component) in components.enumerated() {
            material += "\(index)=\(component.count):\(component)\n"
        }
        return "cli-day-v1-" + CLILedgerText.sha256Hex(material)
    }

    /// The API-price equivalent of one bucket delta, from the content-
    /// addressed pricing snapshot (integer micro-USD rates, one rounding per
    /// bucket delta). An unspecified model is never priced.
    public static func apiEquivalent(
        lane: CLILedgerLane,
        model: String,
        delta: CLILedgerBucketDelta,
        pricing: UsageLedgerPricingSnapshot,
        on date: UsagePricingDate = .current
    ) -> MicroUSD? {
        // `date` is the bucket's day: a dated change (#6) prices each day at
        // its own rate.
        guard model != CLILedgerDimensions.unspecifiedModel,
              let row = pricing.entry(provider: lane.pricingProvider, model: model, on: date),
              PricingProvenance.hasNamedRate(row, for: model) else { return nil }
        var components: [UsageLedgerMoneyMath.Component] = []
        var complete = true
        func add(_ tokens: Int64, _ rate: MicroUSDRatePerMillionTokens?) {
            guard tokens > 0 else { return }
            guard let rate else { complete = false; return }
            components.append((tokens: tokens, rate: rate))
        }
        switch lane {
        case .claudeCode:
            add(delta.input, row.inputRate)
            add(delta.cacheWrite, row.cacheWriteRate)
            add(delta.cacheRead, row.cacheReadRate)
            add(delta.output, row.outputRate)
        case .codexCLI:
            // Normal-context share at the base rates, long-context share at the
            // published multipliers (each rate scaled exactly when it divides).
            add(delta.input - delta.longInput, row.inputRate)
            add(delta.cacheRead - delta.longCacheRead, row.cacheReadRate)
            add(delta.output - delta.longOutput, row.outputRate)
            let inputMultiplier = row.longContextInputMultiplierMicroUnits ?? PricingProvenance.multiplierOneMicroUnits
            let outputMultiplier = row.longContextOutputMultiplierMicroUnits ?? PricingProvenance.multiplierOneMicroUnits
            add(delta.longInput, scaled(row.inputRate, inputMultiplier))
            add(delta.longCacheRead, row.cacheReadRate.flatMap { scaled($0, inputMultiplier) })
            add(delta.longOutput, scaled(row.outputRate, outputMultiplier))
        }
        guard complete, !components.isEmpty, let amount = try? UsageLedgerMoneyMath.amount(components: components),
              amount.value > 0 else { return nil }
        return amount
    }

    static func scaled(_ rate: MicroUSDRatePerMillionTokens, _ multiplierMicro: Int64) -> MicroUSDRatePerMillionTokens? {
        let (product, overflow) = rate.microUSDPerMillionTokens.multipliedReportingOverflow(by: multiplierMicro)
        guard !overflow else { return nil }
        // Half away from zero; exact for every published rate × multiplier.
        return try? MicroUSDRatePerMillionTokens(microUSDPerMillionTokens: (product + 500_000) / 1_000_000)
    }

    /// Round 4: per day fact (`UsageLedgerHourly.factKey`), the hours its
    /// growth from this read happened in — each hour's counts as measured, and
    /// its list price (else its tokens) as the weight its money share is
    /// apportioned by. Keys mirror `facts(...)` exactly.
    public static func hourSplits(
        file: CLILedgerSourceFile,
        read: CLILedgerFileRead,
        installationID: String,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) -> [String: [UsageLedgerHourly.Split]] {
        let lane = file.lane
        let parent = file.parentSessionID ?? (lane == .codexCLI ? read.position.carryIdentity : nil)
        var splits: [String: [UsageLedgerHourly.Split]] = [:]
        for (key, delta) in read.hours.sorted(by: { ($0.key.utcHour, $0.key.bucket.model) < ($1.key.utcHour, $1.key.bucket.model) }) {
            let eventID = eventID(lane: lane, installationID: installationID, parentSessionID: parent,
                                  sessionID: file.sessionID, key: key.bucket)
            let counts = UsageLedgerCounts(
                totalTokens: delta.totalTokens, inputTokens: delta.input, cacheReadTokens: delta.cacheRead,
                cacheWriteTokens: delta.cacheWrite, outputTokens: delta.output, apiCallCount: delta.apiCalls
            )
            let weight = apiEquivalent(lane: lane, model: key.bucket.model, delta: delta, pricing: pricing,
                                       on: .day(key.bucket.dayKey))?.value
                ?? delta.totalTokens
            splits[UsageLedgerHourly.factKey(measurementSource: lane.measurementSource, sourceEventID: eventID),
                   default: []].append(UsageLedgerHourly.Split(utcHour: key.utcHour, counts: counts, weight: weight))
        }
        return splits
    }

    /// Accrues one read's buckets onto the day facts the ledger already holds.
    /// A day fact holds the WHOLE day's measured usage for its bucket; a read
    /// adds its delta and replaces the fact at `stored revision + 1`.
    public static func facts(
        file: CLILedgerSourceFile,
        read: CLILedgerFileRead,
        installationID: String,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current,
        factLookup: (_ sourceEventID: String) throws -> UsageLedgerStoredFactState?
    ) throws -> [UsageLedgerFact] {
        let lane = file.lane
        // A Codex rollout names its parent thread inside the file.
        let parent = file.parentSessionID ?? (lane == .codexCLI ? read.position.carryIdentity : nil)
        var facts: [UsageLedgerFact] = []
        for key in read.buckets.keys.sorted(by: { ($0.dayKey, $0.model, $0.label ?? "") < ($1.dayKey, $1.model, $1.label ?? "") }) {
            guard let delta = read.buckets[key], delta.hasEvidence,
                  let dayStart = AccountingCalendar.date(fromDayKey: key.dayKey) else { continue }
            let eventID = eventID(
                lane: lane, installationID: installationID,
                parentSessionID: parent, sessionID: file.sessionID, key: key
            )
            let stored = try factLookup(eventID)
            let old = stored?.counts ?? UsageLedgerCounts()
            func sum(_ lhs: Int64?, _ rhs: Int64?) -> Int64? {
                switch (lhs, rhs) {
                case (nil, nil): return nil
                default: return (lhs ?? 0) + (rhs ?? 0)
                }
            }
            let cacheWrite: Int64? = lane == .claudeCode ? delta.cacheWrite : nil
            let counts = UsageLedgerCounts(
                totalTokens: (old.totalTokens ?? 0) + delta.totalTokens,
                inputTokens: (old.inputTokens ?? 0) + delta.input,
                cacheReadTokens: (old.cacheReadTokens ?? 0) + delta.cacheRead,
                cacheWriteTokens: sum(old.cacheWriteTokens, cacheWrite),
                outputTokens: (old.outputTokens ?? 0) + delta.output,
                reasoningTokens: sum(old.reasoningTokens, delta.reasoning),
                apiCallCount: (old.apiCallCount ?? 0) + delta.apiCalls,
                toolCallCount: (old.toolCallCount ?? 0) + delta.toolCalls,
                activeMilliseconds: sum(old.activeMilliseconds, delta.activeMs)
            )
            var money: [UsageLedgerMoneyAmount] = []
            let oldAmount = stored?.money.first { $0.kind == .subscriptionAPIEquivalent }?.amount.value ?? 0
            let newAmount = apiEquivalent(lane: lane, model: key.model, delta: delta, pricing: pricing,
                                          on: .day(key.dayKey))?.value ?? 0
            // The fact replaces the entire day. If the rate became available
            // (or disappeared) between reads, a price for only one part would
            // suppress the report's estimate from the full token counts.
            // Tool-only reads have no token price to contribute.
            let oldCovered = (old.totalTokens ?? 0) == 0 || oldAmount > 0
            let newCovered = delta.totalTokens == 0 || newAmount > 0
            if oldCovered && newCovered && oldAmount + newAmount > 0 {
                money = [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(oldAmount + newAmount))]
            }
            let fact = UsageLedgerFact(
                installationID: installationID,
                measurementSource: lane.measurementSource,
                sourceEventID: eventID,
                sourceRevision: (stored?.revision).map { $0 + 1 } ?? 0,
                harness: lane.harness,
                // #168: a bucket with no resolved project keeps the project the
                // day fact already holds; only a new fact falls back to the label.
                projectID: key.projectID ?? stored?.projectID ?? key.label,
                parentSessionID: parent,
                childSessionID: file.sessionID,
                provider: lane.provider,
                model: key.model,
                billingClass: .subscriptionIncluded,
                // Every counter is the transcript's own per-call record; the
                // day is the call's own timestamp in the accounting zone.
                quality: .exactSourceRecorded,
                periodGrain: .day,
                dayKey: key.dayKey,
                counts: counts,
                money: money,
                pricingSnapshotID: money.isEmpty ? nil : pricing.snapshotID,
                sourceAtMs: Int64((dayStart.timeIntervalSince1970 * 1000).rounded()),
                observedAtMs: max(0, delta.lastAtMs)
            )
            try fact.validate()
            facts.append(fact)
        }
        return facts
    }
}

// MARK: - Rounds

/// What one importer round did. Diagnostics only: the ledger is the record.
public struct CLILedgerRoundOutcome: Equatable, Sendable {
    public var filesSeen = 0
    public var filesChanged = 0
    public var filesCommitted = 0
    public var factsWritten = 0
    public var bytesConsumed: Int64 = 0
    public var malformedLines = 0
    public var eventsCoveredByWeeklyTotal = 0
    public var rebaselinedFiles = 0
    public var failedFiles = 0
    /// Changed files the budget did not reach (or reached only part of).
    public var backlogFiles = 0
    public var cancelled = false
    /// #168: this round's share of the one-off project repair, nil when it
    /// did not run (cancelled, failed or switched off).
    public var projectRepair: CLILedgerProjectRepair.Outcome?

    public init() {}

    var launchersChanged = false
    var launcherBacklog = false
    public var hasBacklog: Bool { backlogFiles > 0 || launcherBacklog }

    /// The round changed usage, projects or session labels.
    public var committed: Bool { launchersChanged || filesCommitted > 0 || (projectRepair?.rowsMoved ?? 0) > 0 }
}

/// The CLI transcript importer: discovers files, reads each changed one from
/// its stored position under a per-round byte budget, and commits every file's
/// facts together with its new position in ONE transaction — so a crash can
/// never re-count a line or skip one, and a relaunch reads nothing twice.
///
/// Not thread-safe: the app drives one instance from one actor.
public final class CLILedgerImporter {
    public struct Configuration: Sendable {
        public var claudeProjectsRoot: URL?
        public var codexSessionsRoot: URL?
        /// Local source-home provenance, not measurement/profile dimensions.
        public var profileRoots: [String: String] = [:]
        public var additionalClaudeProjectsRoots: [URL] = []
        public var additionalCodexSessionsRoots: [URL] = []
        public var installationID: String
        /// Bytes read per round across all files. The first run reads every
        /// transcript still on disk, so this is what keeps it from spiking.
        public var roundByteBudget: Int64
        public var pricing: UsageLedgerPricingSnapshot
        /// Bytes per read call (tests shrink it to force mid-file resumes).
        public var readChunkBytes: Int = JSONLChunkReader.defaultChunkBytes
        /// Transcript bytes the one-off project repair reads per round
        /// (`CLILedgerProjectRepair`); 0 switches it off.
        public var projectRepairByteBudget: Int64 = CLILedgerProjectRepair.defaultByteBudget
        var refreshRecordedCheckouts = false

        public init(registry: SourceRegistry, installationID: String, roundByteBudget: Int64 = CLILedgerTiming.roundByteBudget) {
            self.init(claudeProjectsRoot: registry.primary(.claude).root.appendingPathComponent("projects"),
                codexSessionsRoot: registry.primary(.codex).root.appendingPathComponent("sessions"),
                installationID: installationID, roundByteBudget: roundByteBudget)
            refreshRecordedCheckouts = true
            profileRoots = Dictionary((registry.all(.claude) + registry.all(.codex)).compactMap { source in
                source.profileName.map { (source.root.path, $0) }
            }, uniquingKeysWith: { first, _ in first })
            additionalClaudeProjectsRoots = registry.all(.claude).dropFirst().map { $0.root.appendingPathComponent("projects") }
            additionalCodexSessionsRoots = registry.all(.codex).dropFirst().map { $0.root.appendingPathComponent("sessions") }
        }

        public init(
            claudeProjectsRoot: URL?,
            codexSessionsRoot: URL?,
            installationID: String,
            roundByteBudget: Int64 = 32 * 1024 * 1024,
            pricing: UsageLedgerPricingSnapshot = PricingProvenance.current
        ) {
            self.claudeProjectsRoot = claudeProjectsRoot
            self.codexSessionsRoot = codexSessionsRoot
            self.installationID = installationID
            self.roundByteBudget = roundByteBudget
            self.pricing = pricing
        }
    }

    struct CachedCursor {
        var revision: Int64
        var position: UsageLedgerTranscriptPosition
        var basis: UsageLedgerCursorBasis
        var checkEmptyTranscript = false
        var checkLauncher = false
    }

    public var configuration: Configuration
    /// Legacy weekly totals per lane (see `CLILedgerCoverage`).
    public var legacyWeekKeys: [CLILedgerLane: Set<String>] = [:]
    private var cursors: [String: CachedCursor] = [:]
    private var loadedCursorIDs: Set<String> = []
    /// #168: when the repair last said it is waiting on a backlog.
    private var repairWaitLoggedAt: Date?
    private var checkedLaunchers = false

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Every transcript file both lanes currently have on disk.
    public func discover() -> [CLILedgerSourceFile] {
        var files: [CLILedgerSourceFile] = []
        for root in [configuration.claudeProjectsRoot].compactMap({ $0 }) + configuration.additionalClaudeProjectsRoots {
            files += CLILedgerDiscovery.claudeFiles(projectsRoot: root)
        }
        for root in [configuration.codexSessionsRoot].compactMap({ $0 }) + configuration.additionalCodexSessionsRoots {
            files += CLILedgerDiscovery.codexFiles(sessionsRoot: root)
            files += CLILedgerDiscovery.codexFiles(sessionsRoot: root.deletingLastPathComponent().appendingPathComponent("archived_sessions"))
        }
        // Copies/moves share a producer identity; prefer the longest generation
        // and retain the same cursor when an active rollout becomes archived.
        var byCursor: [String: CLILedgerSourceFile] = [:]
        for file in files {
            if let old = byCursor[file.cursorID], old.sizeBytes >= file.sizeBytes { continue }
            byCursor[file.cursorID] = file
        }
        return byCursor.values.sorted { $0.cursorID < $1.cursorID }
    }

    /// The coverage rule per lane for one set of discovered files.
    public func coverage(for files: [CLILedgerSourceFile]) -> [CLILedgerLane: CLILedgerCoverage] {
        var result: [CLILedgerLane: CLILedgerCoverage] = [:]
        for lane in CLILedgerLane.allCases {
            let oldest = files.filter { $0.lane == lane }.map(\.modifiedMs).min()
            result[lane] = CLILedgerCoverage(
                completeFromDayKey: CLILedgerCoverage.completeFromDayKey(oldestModifiedMs: oldest),
                legacyWeekKeys: legacyWeekKeys[lane] ?? []
            )
        }
        return result
    }

    /// One bounded round. Files are taken most-recently-written first, so live
    /// sessions stay current while the history backfill proceeds.
    public func runRound(
        store: UsageLedgerStore,
        nowMs: Int64,
        isCancelled: () -> Bool = { false }
    ) -> CLILedgerRoundOutcome {
        var outcome = CLILedgerRoundOutcome()
        if configuration.refreshRecordedCheckouts, !isCancelled(), UsageProjectResolver.shared.refreshRecordedCheckouts() {
            do { try store.inTransaction { try store.reconcileProjectNames() } }
            catch { outcome.failedFiles += 1 }
        }
        let files = discover()
        outcome.filesSeen = files.count
        let coverage = coverage(for: files)

        var changed: [(file: CLILedgerSourceFile, cursor: CachedCursor?, revisit: Bool)] = []
        for file in files {
            let cursor: CachedCursor?
            do {
                cursor = try cachedCursor(for: file, store: store)
            } catch {
                outcome.failedFiles += 1
                continue
            }
            try? recordSubagent(file: file, parent: file.parentSessionID ?? cursor?.position.carryIdentity, startedAtMs: nil, store: store)
            let unchanged = cursor.map {
                $0.position.sourceSizeBytes == file.sizeBytes && $0.position.sourceModifiedMs == file.modifiedMs
                    && $0.position.byteOffset <= file.sizeBytes
            } ?? false
            let revisit = unchanged && cursor?.checkEmptyTranscript == true
            if unchanged && !revisit { continue }
            changed.append((file, cursor, revisit))
        }
        outcome.filesChanged = changed.count
        changed.sort {
            if $0.revisit != $1.revisit { return !$0.revisit }
            return $0.file.modifiedMs > $1.file.modifiedMs
        }

        var budget = configuration.roundByteBudget
        for (index, entry) in changed.enumerated() {
            if isCancelled() {
                outcome.cancelled = true
                outcome.backlogFiles += changed.count - index
                break
            }
            guard budget > 0 else {
                outcome.backlogFiles += changed.count - index
                break
            }
            let file = entry.file
            var cursor = entry.cursor
            // #218: Only retry a complete, unchanged first read that
            // saw no assistant. A duration, another copy of the session,
            // or any prior recorded usage rules out an additive replay.
            if entry.revisit {
                do {
                    let occupied = try store.withStatement("""
                        SELECT 1 FROM usage_fact WHERE installation_id = ?
                          AND measurement_source = ? AND child_session_id = ? LIMIT 1
                        """) { statement in
                        try store.bind(statement, 1, self.configuration.installationID)
                        try store.bind(statement, 2, file.lane.measurementSource)
                        try store.bind(statement, 3, file.sessionID)
                        return try store.stepRow(statement)
                    }
                    if occupied {
                        cursors[file.cursorID]?.checkEmptyTranscript = false
                        continue
                    }
                } catch {
                    outcome.failedFiles += 1
                    continue
                }
            }
            let laneCoverage = coverage[file.lane] ?? .everything
            // A file that shrank below its read position was rewritten: its
            // old lines were counted already, so it is re-read for CONTEXT only
            // (no usage) and its position rebaselined at the new end.
            let rewritten = (cursor?.position.byteOffset ?? 0) > file.sizeBytes
            if rewritten { outcome.rebaselinedFiles += 1 }
            let read = CLILedgerReader.read(
                file: file,
                from: rewritten || entry.revisit ? nil : cursor?.position,
                basis: rewritten ? UsageLedgerCursorBasis() : (cursor?.basis ?? UsageLedgerCursorBasis()),
                byteBudget: rewritten ? Int64.max : budget,
                coverage: laneCoverage,
                pricing: configuration.pricing,
                emitUsage: !rewritten,
                chunkBytes: configuration.readChunkBytes,
                isCancelled: isCancelled
            )
            guard let read else {
                if isCancelled() {
                    outcome.cancelled = true
                    outcome.backlogFiles += changed.count - index
                    break
                }
                outcome.failedFiles += 1
                continue
            }
            budget -= read.bytesConsumed
            outcome.bytesConsumed += read.bytesConsumed
            outcome.malformedLines += read.malformedLines
            outcome.eventsCoveredByWeeklyTotal += read.eventsCoveredByWeeklyTotal
            if !read.reachedEnd { outcome.backlogFiles += 1 }

            do {
                let facts = try CLILedgerPlanner.facts(
                    file: file,
                    read: read,
                    installationID: configuration.installationID,
                    pricing: configuration.pricing
                ) { eventID in
                    try store.factState(
                        installationID: self.configuration.installationID,
                        measurementSource: file.lane.measurementSource,
                        sourceEventID: eventID,
                        grain: .day
                    )
                }
                let revision = (cursor?.revision).map { $0 + 1 } ?? 0
                let update = UsageLedgerCursorUpdate(
                    adapterID: file.lane.adapterID,
                    cursorID: file.cursorID,
                    sourceRevision: revision,
                    basis: read.basis,
                    observedAtMs: max(0, nowMs),
                    schemaEpoch: file.lane == .claudeCode ? "assistant-json-v2" : nil,
                    transcript: read.position
                )
                // Cancellation is checked at the storage boundary: a cancelled
                // round writes nothing for this file.
                if isCancelled() {
                    outcome.cancelled = true
                    outcome.backlogFiles += 1
                    break
                }
                // Round 4: the same growth, placed in the hours it happened.
                let hours = CLILedgerPlanner.hourSplits(file: file, read: read,
                                                        installationID: configuration.installationID,
                                                        pricing: configuration.pricing)
                _ = try store.apply(facts: facts, cursors: [update], coverageEvents: [], hours: .split(hours),
                                    t3Launch: read.launchedByT3 ? (configuration.installationID, file) : nil)
                try? recordSubagent(file: file, parent: file.parentSessionID ?? read.position.carryIdentity, startedAtMs: facts.compactMap(\.sourceAtMs).min(), store: store)
                cursor = CachedCursor(revision: revision, position: read.position, basis: read.basis,
                                      checkLauncher: cursor?.checkLauncher == true && !read.launchedByT3)
                cursors[file.cursorID] = cursor
                outcome.filesCommitted += 1
                outcome.factsWritten += facts.count
            } catch {
                // The file is retried next round from its unchanged position:
                // nothing was written for it.
                cursors.removeValue(forKey: file.cursorID)
                loadedCursorIDs.remove(file.cursorID)
                outcome.failedFiles += 1
            }
        }
        // #168: a bounded share of the one-off repair (its own byte, session
        // and row caps), only once new usage is caught up: live usage always
        // goes first. Once done it only reads its marker.
        if !outcome.cancelled, !outcome.hasBacklog, configuration.projectRepairByteBudget > 0 {
            outcome.projectRepair = try? CLILedgerProjectRepair.run(
                store: store, files: files, installationID: configuration.installationID,
                byteBudget: configuration.projectRepairByteBudget, isCancelled: isCancelled)
            if outcome.projectRepair?.cancelled == true { outcome.cancelled = true }
        } else if outcome.hasBacklog, configuration.projectRepairByteBudget > 0,
                  repairWaitLoggedAt.map({ Date().timeIntervalSince($0) >= 3600 }) ?? true,
                  !CLILedgerProjectRepair.isDone(store: store) {
            // Seen at most once an hour, so a repair that never gets its turn shows.
            repairWaitLoggedAt = Date()
            NSLog("Usage project repair (Claude Code, Codex): waiting, %d files of new usage still to read", outcome.backlogFiles)
        }
        if !checkedLaunchers, !outcome.cancelled, !outcome.hasBacklog {
            let older = files.filter { cursors[$0.cursorID]?.checkLauncher == true }
            if older.isEmpty {
                checkedLaunchers = outcome.failedFiles == 0
            } else if let result = try? CLISessionLauncher.backfill(store: store, installation: configuration.installationID,
                                                                    files: older, isCancelled: isCancelled) {
                outcome.launchersChanged = result.changed
                outcome.launcherBacklog = result.more
                checkedLaunchers = !result.more
            }
        }
        return outcome
    }

    private func recordSubagent(file: CLILedgerSourceFile, parent: String?, startedAtMs: Int64?, store: UsageLedgerStore) throws {
        guard let parent, let root = configuration.profileRoots.keys.sorted(by: { $0.count > $1.count }).first(where: { file.path.hasPrefix($0 + "/") }),
              let profile = configuration.profileRoots[root] else { return }
        try store.recordSessionAttribution(installationID: configuration.installationID, profileID: profile, sessionID: file.sessionID,
            parentSessionID: parent, harness: file.lane.harness, startedAtMs: startedAtMs)
    }

    private func cachedCursor(for file: CLILedgerSourceFile, store: UsageLedgerStore) throws -> CachedCursor? {
        if let cached = cursors[file.cursorID] { return cached }
        if loadedCursorIDs.contains(file.cursorID) { return nil }
        let record = try store.cursor(adapterID: file.lane.adapterID, cursorID: file.cursorID)
        loadedCursorIDs.insert(file.cursorID)
        guard let record, let position = record.transcript else { return nil }
        // The old reader skipped even well-formed assistant messages
        // written with spaces. Its last model is set by every counted
        // message. A revision after the first may be a file truncation.
        let checkEmpty = file.lane == .claudeCode && record.schemaEpoch == nil && record.sourceRevision == 0
            && record.basis == UsageLedgerCursorBasis() && position.carryModel == nil
            && position.carryIdentity == nil && position.carryAtMs == nil
            && position.byteOffset > 0 && position.byteOffset == position.sourceSizeBytes
        let cached = CachedCursor(revision: record.sourceRevision, position: position, basis: record.basis,
                                  checkEmptyTranscript: checkEmpty, checkLauncher: true)
        cursors[file.cursorID] = cached
        return cached
    }
}

// MARK: - Legacy weekly archive (pre-transcript weeks)

/// Wires Plan 2's legacy importer to the app's weekly JSON archives
/// (`weekly-reports/*.json` for Claude Code, `codex-weekly-reports/*.json` for
/// Codex CLI) — the only record of the weeks whose transcripts are gone.
///
/// Each file is imported ONCE per content digest (an unchanged file is a no-op
/// through the import receipt), as WEEK facts only, split by project. A report
/// reads a week from its day facts or from its weekly total, never both
/// (`UsageLedgerWeekComposition`).
///
/// Quality is honest per lane: Codex weekly totals are `reconstructed` (rolled
/// up by the app from cumulative token counts). Claude Code weekly totals are
/// `estimated`: the app's old weekly parser counted every streamed line of a
/// response, so those totals overstate usage (about 1.9x where transcripts and
/// archive overlap); they are imported CORRECTED
/// (`UsageLedgerLegacyCorrection.current`) and read as
/// approximate.
///
/// A week saved by a build that counts each response once and whose ledger
/// reads the transcripts itself carries `"writtenAlongsideTranscriptLedger":
/// true` (#143). Such an archive is a FALLBACK only: it is imported as week
/// facts, uncorrected and `reconstructed` in both lanes, so a report uses it
/// when the ledger has no day fact for that week; it never stands in for the
/// transcripts (`Outcome.weeksStandingInForTranscripts`).
public enum CLILedgerLegacyWeeks {
    public struct Outcome: Equatable, Sendable {
        public var imported = 0
        public var unchanged = 0
        public var failed: [String] = []
        /// Weeks whose weekly total carries usage.
        public var weeksWithUsage: Set<String> = []
        /// The weeks with usage that may stand in for missing transcript days
        /// (`CLILedgerImporter.legacyWeekKeys`): those whose archive was
        /// written before the ledger read transcripts and for which the
        /// ledger holds no day fact of this lane yet. Once a week has a day
        /// fact, reports read it from its days, so leaving more of its
        /// transcript unread would drop that usage from every report. A week
        /// saved alongside the transcript ledger never stands in: it holds only
        /// the sessions visualizer saw, and the ledger may not have read that
        /// week yet (#143).
        public var weeksStandingInForTranscripts: Set<String> = []
        public init() {}
    }

    /// The archive key (`WeeklySnapshot.writtenAlongsideTranscriptLedger`) a
    /// build writes when it counts each response once and its ledger reads the
    /// transcripts itself.
    public static let transcriptLedgerMarkerKey = "writtenAlongsideTranscriptLedger"

    /// The one place that decides, from the archive's own bytes, whether it
    /// was saved alongside the transcript ledger: only a top-level JSON
    /// boolean `true` says so. A missing key, `false`, `null`, a number, a
    /// string or unreadable JSON means an older archive.
    public static func isWrittenAlongsideTranscriptLedger(_ data: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let value = object[transcriptLedgerMarkerKey] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    /// True when this archive's totals count each response once and can only
    /// be a fallback: it was saved alongside the transcript ledger, or its
    /// totals are the ledger's own for that week (#234,
    /// `SavedWeekLedgerCheck`). Totals that came from the ledger are never
    /// imported back as an old over-counted week, and never stand in for the
    /// transcripts they were read from.
    public static func isFallbackOnly(_ data: Data) -> Bool {
        if isWrittenAlongsideTranscriptLedger(data) { return true }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return object[SavedWeekLedgerCheck.key] as? String == SavedWeekLedgerCheck.ledgerValue
    }

    /// Import options for an archive of `lane` whose provenance is not known
    /// to be the transcript ledger's: the old Claude per-line overcount is
    /// corrected and labelled `estimated`.
    public static func options(for lane: CLILedgerLane) -> UsageLedgerLegacyImportOptions {
        options(for: lane, writtenAlongsideTranscriptLedger: false)
    }

    /// Import options for this archive's bytes (both the local import and
    /// another Mac's folder use this).
    public static func options(for lane: CLILedgerLane, archive data: Data) -> UsageLedgerLegacyImportOptions {
        options(for: lane, writtenAlongsideTranscriptLedger: isFallbackOnly(data))
    }

    private static func options(for lane: CLILedgerLane,
                                writtenAlongsideTranscriptLedger: Bool) -> UsageLedgerLegacyImportOptions {
        // The old Claude archive over-counted (every streamed line); its weeks
        // are corrected and stay `estimated` (approximate). A week saved
        // alongside the transcript ledger was counted once per response, so it
        // is a plain `reconstructed` rollup, like Codex.
        let overcounted = lane == .claudeCode && !writtenAlongsideTranscriptLedger
        return UsageLedgerLegacyImportOptions(
            emitDayFacts: false,
            splitWeekByProject: true,
            weekQuality: overcounted ? .estimated : .reconstructed,
            providerLabel: lane.provider,
            correction: overcounted ? .current : nil
        )
    }

    /// Imports every `<week>.json` in `directory` (read only; never modified).
    public static func importArchive(
        directory: URL,
        lane: CLILedgerLane,
        installationID: String,
        store: UsageLedgerStore,
        importedAtMs: Int64
    ) -> Outcome {
        var outcome = Outcome()
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".json") && AccountingCalendar.isValidWeekKey(String($0.dropLast(5))) }
            .sorted()
        for name in names {
            let identity = UsageLedgerLegacySourceIdentity(
                shape: .weeklySnapshot,
                lane: lane.legacyLane,
                sourceName: name
            )
            do {
                let url = directory.appendingPathComponent(name)
                guard !url.pathComponents.contains("..") else {
                    throw UsageLedgerError.pathTraversalIdentifier(url.path)
                }
                let data = try Data(contentsOf: url)
                let fallbackOnly = isFallbackOnly(data)
                let plan = try UsageLedgerLegacyImport.plan(
                    data: data,
                    identity: identity,
                    installationID: installationID,
                    importedAtMs: importedAtMs,
                    options: options(for: lane, writtenAlongsideTranscriptLedger: fallbackOnly)
                )
                if plan.facts.contains(where: { fact in
                    (fact.counts.totalTokens ?? 0) > 0 || fact.money.contains { $0.amount.value > 0 }
                }) {
                    outcome.weeksWithUsage.insert(plan.weekKey)
                    if !fallbackOnly, let span = UsageLedgerWeekSpan(weekKey: plan.weekKey),
                       (try? store.hasDayFacts(installationID: installationID, harness: lane.harness, week: span)) == false {
                        outcome.weeksStandingInForTranscripts.insert(plan.weekKey)
                    }
                }
                switch try store.importLegacyPlan(plan, importedAtMs: importedAtMs) {
                case .unchanged: outcome.unchanged += 1
                case .imported: outcome.imported += 1
                }
            } catch {
                outcome.failed.append(name)
            }
        }
        return outcome
    }
}

// MARK: - Small helpers

enum CLILedgerText {
    static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A value usable as a ledger identifier, or nil.
    static func boundedIdentifier(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= UsageLedgerLimits.maximumIdentifierLength,
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return trimmed
    }

    static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber {
            // Booleans bridge to NSNumber too; a flag is not a counter.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let double = number.doubleValue
            guard double.isFinite, double >= 0, double < 9.0e15 else { return nil }
            return number.int64Value
        }
        return nil
    }

    /// `YYYY-MM-DDTHH:MM:SS[.fff]Z` (both transcript shapes) parsed by hand;
    /// anything else falls back to Foundation's ISO-8601 parser.
    static func timestampMs(_ value: Any?) -> Int64? {
        guard let text = value as? String else { return nil }
        let bytes = Array(text.utf8)
        func digits(_ from: Int, _ count: Int) -> Int? {
            guard from + count <= bytes.count else { return nil }
            var result = 0
            for index in from ..< from + count {
                let byte = bytes[index]
                guard byte >= 48, byte <= 57 else { return nil }
                result = result * 10 + Int(byte - 48)
            }
            return result
        }
        if bytes.count >= 20, bytes.last == 90, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
           bytes[13] == 58, bytes[16] == 58,
           let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
           let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2),
           (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61 {
            var millis = 0
            if bytes.count > 21, bytes[19] == 46 {
                let fractionCount = bytes.count - 21
                guard let fraction = digits(20, fractionCount) else { return nil }
                var scaled = fraction
                var places = fractionCount
                while places > 3 { scaled /= 10; places -= 1 }
                while places < 3 { scaled *= 10; places += 1 }
                millis = scaled
            } else if bytes.count != 20 {
                return nil
            }
            // Days from civil (Howard Hinnant), proleptic Gregorian, UTC.
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let mp = (month + 9) % 12
            let doy = (153 * mp + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = era * 146_097 + doe - 719_468
            let seconds = Int64(days) * 86_400 + Int64(hour * 3600 + minute * 60 + second)
            let ms = seconds * 1000 + Int64(millis)
            return ms > 0 ? ms : nil
        }
        guard let date = try? Date(text, strategy: .iso8601) else { return nil }
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        return ms > 0 ? ms : nil
    }
}
