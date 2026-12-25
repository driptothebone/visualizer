import Foundation

/// #234: a saved Claude Code week agrees with the usage ledger's Claude Code
/// usage for that week, tokens and sessions.
///
/// The weekly file is written at rollover from the sessions visualizer
/// listed. Two things made it wrong while the ledger was right:
///
/// - Builds before #143 saved the ledger's CURRENT week as the ended week's
///   totals. At the first scan after Monday 00:00 that is the new week, so
///   the file says 0 tokens whatever the week used.
/// - The entries hold only the sessions the scanner listed. Before #194 it
///   did not read T3 Code's own Claude folder, so a week run there has no
///   entry and no session, and an entry is not read again when its session is
///   resumed and ends a second time.
///
/// The ledger reads every transcript itself, by day. So each saved week is
/// checked against it once, after the ledger has caught up
/// (`CLILedgerIngestionService`), and the file then says what was decided
/// (`key`):
///
/// - `ledger`: the tokens, cost and session count are the ledger's for that
///   week. A week the ledger reaches back to and holds nothing for is a real
///   zero.
/// - `unknown`: sessions ran, their usage was saved as 0, and the ledger does
///   not hold that week. The week reads as unknown, never as zero.
///
/// Only weeks that can be wrong are touched: one saved alongside the
/// transcript ledger (#143), or one saved with 0 tokens. A week from before
/// the ledger with its own totals is left exactly as it is. The entries keep
/// their values; a rewritten file is serialised again, so a number may print
/// with more digits.
public enum SavedWeekLedgerCheck {
    /// The archive key that records the check (`WeeklySnapshot.ledgerCheck`).
    public static let key = "ledgerCheck"
    /// The totals are the ledger's for that week.
    public static let ledgerValue = "ledger"
    /// The week's usage was not saved and the ledger does not hold it.
    public static let unknownValue = "unknown"

    /// What `history` says for a week whose usage is unknown.
    public static let unknownReason =
        "This week's usage was not saved, and the usage history does not reach back to it."

    /// The saved week, as far as the check reads it.
    public struct SavedWeek: Equatable, Sendable {
        public var tokens: Int
        public var sessions: Int
        public var activeTime: Double
        public var entryCount: Int
        public var entryTokens: Int
        public var entryActiveTime: Double
        /// `CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger`.
        public var writtenAlongsideTranscriptLedger: Bool
        public var check: String?

        public init(tokens: Int, sessions: Int, activeTime: Double, entryCount: Int, entryTokens: Int,
                    entryActiveTime: Double, writtenAlongsideTranscriptLedger: Bool, check: String?) {
            self.tokens = tokens
            self.sessions = sessions
            self.activeTime = activeTime
            self.entryCount = entryCount
            self.entryTokens = entryTokens
            self.entryActiveTime = entryActiveTime
            self.writtenAlongsideTranscriptLedger = writtenAlongsideTranscriptLedger
            self.check = check
        }
    }

    /// What the ledger holds for that week of that tool on this Mac.
    public struct LedgerWeek: Equatable, Sendable {
        /// The week has a day fact: its totals are the transcripts' own.
        public var hasDayFacts: Bool
        /// The ledger's day record of this tool starts on or before the
        /// week's last day, so a week with no day fact had no usage.
        public var reachesBack: Bool
        public var tokens: Int
        public var costUSD: Double
        public var costIsKnown: Bool
        public var sessions: Int

        public init(hasDayFacts: Bool, reachesBack: Bool, tokens: Int = 0, costUSD: Double = 0,
                    costIsKnown: Bool = true, sessions: Int = 0) {
            self.hasDayFacts = hasDayFacts
            self.reachesBack = reachesBack
            self.tokens = tokens
            self.costUSD = costUSD
            self.costIsKnown = costIsKnown
            self.sessions = sessions
        }
    }

    public struct Totals: Equatable, Sendable {
        public var tokens: Int
        public var costUSD: Double
        public var costIsKnown: Bool
        public var sessions: Int
        /// The saved active time, or the entries' when none was saved. The
        /// ledger's transcript facts carry no active time.
        public var activeTime: Double
    }

    public enum Decision: Equatable, Sendable {
        /// Nothing to write.
        case leave
        case ledger(Totals)
        case unknown
    }

    public static func decide(saved: SavedWeek, ledger: LedgerWeek) -> Decision {
        // Checked once: the ledger's totals stay as they were written.
        if saved.check == ledgerValue { return .leave }
        // A week from before the ledger with totals of its own.
        guard saved.writtenAlongsideTranscriptLedger || saved.tokens == 0 else { return .leave }

        let activeTime = saved.activeTime > 0 ? saved.activeTime : saved.entryActiveTime
        if ledger.hasDayFacts {
            return .ledger(Totals(tokens: ledger.tokens, costUSD: ledger.costUSD, costIsKnown: ledger.costIsKnown,
                                  sessions: ledger.sessions, activeTime: activeTime))
        }
        // The ledger holds nothing for the week. A week saved by a build that
        // sums its own entries keeps them.
        if saved.writtenAlongsideTranscriptLedger { return .leave }
        // Saved with 0 tokens. Its own entries holding tokens say the zero is
        // wrong; the ledger cannot say what the week used.
        if saved.entryTokens > 0 { return saved.check == unknownValue ? .leave : .unknown }
        if ledger.reachesBack {
            return .ledger(Totals(tokens: 0, costUSD: 0, costIsKnown: true, sessions: 0, activeTime: activeTime))
        }
        // Sessions were listed and nothing says what they used.
        if saved.entryCount > 0 || saved.sessions > 0 {
            return saved.check == unknownValue ? .leave : .unknown
        }
        return .leave
    }

    // MARK: - The saved files

    public struct Outcome: Equatable, Sendable {
        /// Week files whose totals are now the ledger's.
        public var rebuilt: [String] = []
        /// Week files now marked unknown.
        public var unknown: [String] = []
        /// Week files that could not be read, checked or written this time.
        public var failed: [String] = []
        public init() {}
    }

    /// Checks every `<week>.json` in `directory` that is not in `settled`
    /// against `store`, and rewrites the ones the ledger corrects (and their
    /// Markdown report, when there is one). Each file looked at is added to
    /// `settled`, so a caller that runs this every round reads each file once
    /// per launch: a week that just ended on the round after it is saved, a
    /// week the ledger did not hold again at the next launch. A week whose
    /// totals are already the ledger's is never rewritten. Run it only when
    /// the ledger has read every transcript.
    @discardableResult
    public static func checkClaudeWeeks(directory: URL, store: UsageLedgerStore, installationID: String,
                                        settled: inout Set<String>) -> Outcome {
        var outcome = Outcome()
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".json") && AccountingCalendar.isValidWeekKey(String($0.dropLast(5))) }
            .sorted()
        var firstDay: String?
        var firstDayRead = false
        for name in names where !settled.contains(name) {
            let weekKey = String(name.dropLast(5))
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["weekId"] as? String == weekKey,
                  let saved = savedWeek(object, data: data),
                  let span = UsageLedgerWeekSpan(weekKey: weekKey) else {
                // Not a week this build can read: never rewritten.
                settled.insert(name)
                continue
            }
            // The file alone settles these: no ledger read.
            if saved.check == ledgerValue || !(saved.writtenAlongsideTranscriptLedger || saved.tokens == 0) {
                settled.insert(name)
                continue
            }
            do {
                var ledger = LedgerWeek(hasDayFacts: false, reachesBack: false)
                ledger.hasDayFacts = try store.hasDayFacts(installationID: installationID, harness: .claudeCode, week: span)
                if ledger.hasDayFacts {
                    guard let value = try LedgerWeeklyTotals.readComplete(
                        store: store, weekKey: weekKey, installationID: installationID, only: .claude
                    ) else { throw UsageLedgerError.invalidArgument("no weekly value") }
                    ledger.tokens = value.tokens
                    ledger.costUSD = value.costUSD
                    ledger.costIsKnown = value.unpricedFacts == 0
                    ledger.sessions = value.sessionCount
                } else {
                    if !firstDayRead {
                        firstDay = try store.firstDayKey(installationID: installationID, harness: .claudeCode)
                        firstDayRead = true
                    }
                    if let firstDay { ledger.reachesBack = firstDay <= span.lastDayKey }
                }
                switch decide(saved: saved, ledger: ledger) {
                case .leave:
                    break
                case .unknown:
                    object[key] = unknownValue
                    try write(object, to: url)
                    outcome.unknown.append(name)
                case .ledger(let totals):
                    object["totalTokens"] = totals.tokens
                    object["totalCost"] = totals.costUSD
                    object["totalCostIsKnown"] = totals.costIsKnown
                    object["totalSessionCount"] = totals.sessions
                    object["totalActiveTime"] = totals.activeTime
                    object[key] = ledgerValue
                    try write(object, to: url)
                    rewriteReport(object, totals: totals, directory: directory)
                    outcome.rebuilt.append(name)
                }
                settled.insert(name)
            } catch {
                // The ledger or the file could not be read or written: the
                // next round tries this week again.
                outcome.failed.append(name)
            }
        }
        return outcome
    }

    /// The fields the check reads, or nil when the file is not a saved week.
    static func savedWeek(_ object: [String: Any], data: Data) -> SavedWeek? {
        guard let tokens = int(object["totalTokens"]), let sessions = int(object["totalSessionCount"]),
              let activeTime = (object["totalActiveTime"] as? NSNumber)?.doubleValue,
              let entries = object["sessionSummaries"] as? [[String: Any]] else { return nil }
        return SavedWeek(
            tokens: tokens,
            sessions: sessions,
            activeTime: activeTime,
            entryCount: entries.count,
            entryTokens: entries.reduce(0) { $0 + (int($1["tokens"]) ?? 0) },
            entryActiveTime: entries.reduce(0) { $0 + (($1["activeTime"] as? NSNumber)?.doubleValue ?? 0) },
            writtenAlongsideTranscriptLedger: CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(data),
            check: object[key] as? String
        )
    }

    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double < 9.0e15, double == double.rounded() else { return nil }
        return number.intValue
    }

    private static func write(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try SecureAtomicFileWriter.write(data, to: url)
    }

    /// The week's Markdown report said the same wrong totals: written again
    /// from the corrected file when there is one. Best effort; the JSON file
    /// is the record.
    private static func rewriteReport(_ object: [String: Any], totals: Totals, directory: URL) {
        guard let start = (object["weekStart"] as? NSNumber)?.doubleValue,
              let entriesData = try? JSONSerialization.data(withJSONObject: object["sessionSummaries"] ?? []),
              let entries = try? JSONDecoder().decode([SessionSummary].self, from: entriesData) else { return }
        let weekStart = Date(timeIntervalSinceReferenceDate: start)
        let url = directory.appendingPathComponent(WeeklyReportBuilder.fileName(weekStart: weekStart))
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let toolCounts = (object["toolCountsAggregate"] as? [String: Any] ?? [:]).compactMapValues { int($0) }
        let content = WeeklyReportBuilder.markdown(
            provider: .claude,
            weekStart: weekStart,
            tokens: totals.tokens,
            activeTime: totals.activeTime,
            cost: totals.costUSD,
            totalSessionCount: totals.sessions,
            peakConcurrentSessions: int(object["peakConcurrentSessions"]) ?? 0,
            totalHookBlocks: int(object["totalHookBlocks"]) ?? 0,
            totalSubagentsSpawned: int(object["totalSubagentsSpawned"]) ?? 0,
            totalCompactions: int(object["totalCompactions"]) ?? 0,
            totalCacheCreation: int(object["totalCacheCreation"]) ?? 0,
            totalCacheRead: int(object["totalCacheRead"]) ?? 0,
            toolCountsAggregate: toolCounts,
            summaries: WeeklySubprocessChildren.folded(entries)
        )
        try? SecureAtomicFileWriter.write(Data(content.utf8), to: url)
    }
}

extension UsageLedgerStore {
    /// The first day this installation holds a day fact of `harness` for, or
    /// nil when it holds none.
    func firstDayKey(installationID: String, harness: UsageHarness) throws -> String? {
        try withStatement(
            "SELECT min(day_key) FROM usage_fact WHERE installation_id = ? AND harness = ? AND period_grain = 'day';"
        ) { statement -> String? in
            try self.bind(statement, 1, installationID)
            try self.bind(statement, 2, harness.rawValue)
            guard try self.stepRow(statement) else { return nil }
            return self.columnText(statement, 0)
        }
    }
}

extension HistoryToolRow {
    /// A saved week's row as `history` shows it (#234). A week whose usage is
    /// unknown has no number at all and says why. A week whose totals are the
    /// ledger's and that saved no active time has usage without a measured
    /// active time: that reads as unknown, not as zero seconds.
    public func applying(ledgerCheck: String?) -> HistoryToolRow {
        var row = self
        switch ledgerCheck {
        case SavedWeekLedgerCheck.unknownValue:
            row.tokens = nil
            row.costUSD = nil
            row.sessions = nil
            row.activeSeconds = nil
            row.unavailableReason = SavedWeekLedgerCheck.unknownReason
        case SavedWeekLedgerCheck.ledgerValue:
            if (tokens ?? 0) > 0, activeSeconds == 0 { row.activeSeconds = nil }
        default:
            break
        }
        return row
    }
}
