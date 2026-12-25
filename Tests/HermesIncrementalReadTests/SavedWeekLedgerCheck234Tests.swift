import Foundation
import XCTest
@testable import ClaudeVisualizerCore

/// #234: `visualizer history` showed the Claude row with 0 tokens (and 0 or a
/// few sessions) for weeks whose Claude Code usage the usage ledger holds.
/// The saved week files said so: builds before #143 saved the ledger's
/// current (new) week as the ended week's totals, and the scanner listed no
/// session run from T3 Code's own Claude folder before #194.
///
/// Each saved week is now checked once against the ledger's own total for
/// that week (`SavedWeekLedgerCheck`). These tests pin what the check writes,
/// what it leaves alone and what `history` then shows. Synthetic data only;
/// every store and folder is temporary. The last test runs the check on a
/// copy of a real data folder when one is named; it prints counts only.
final class SavedWeekLedgerCheck234Tests: XCTestCase {
    private static let week = "2026-W38"
    private static let name = "2026-W38.json"

    // MARK: A week saved as zero

    /// The reported case: the file says 0 tokens and 0 sessions, the ledger
    /// holds the week's transcripts. The file takes the ledger's tokens and
    /// session count, once.
    func testAWeekSavedAsZeroTakesTheLedgersTokensAndSessionsOnce() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.addUsage(day: "2026-09-15", session: "a", tokens: 100)
        try f.addUsage(day: "2026-09-16", session: "a", tokens: 50)
        try f.addUsage(day: "2026-09-17", session: "a-sub", parent: "a", tokens: 30)
        try f.addUsage(day: "2026-09-20", session: "b", tokens: 70)
        // The next week's Monday is not this week's.
        try f.addUsage(day: "2026-09-21", session: "b", tokens: 9_000)
        try f.save(tokens: 0, sessions: 0, entries: [])
        try f.saveReport(tokens: 0, sessions: 0)

        var settled = Set<String>()
        let outcome = f.check(&settled)
        XCTAssertEqual(outcome.rebuilt, [Self.name])
        XCTAssertEqual(outcome.unknown, [])
        XCTAssertEqual(outcome.failed, [])
        XCTAssertEqual(settled, [Self.name])

        let saved = try f.read()
        XCTAssertEqual(saved["totalTokens"] as? Int, 250, "the ledger's tokens for that week")
        XCTAssertEqual(saved["totalSessionCount"] as? Int, 2, "a subagent's own transcript is not a session")
        XCTAssertEqual(saved[SavedWeekLedgerCheck.key] as? String, SavedWeekLedgerCheck.ledgerValue)
        XCTAssertEqual(try LedgerWeeklyTotals.read(store: f.store, weekKey: Self.week, installationID: f.installation)[.claude]?.tokens, 250)
        XCTAssertEqual(try LedgerWeeklyTotals.read(store: f.store, weekKey: Self.week, installationID: f.installation)[.claude]?.sessionCount, 2)

        let report = try String(contentsOf: f.reportURL, encoding: .utf8)
        XCTAssertTrue(report.contains("**Sessions**: 2 total"), "the Markdown report is written again")
        XCTAssertFalse(report.contains("**Sessions**: 0 total"))

        // Once: a later launch reads the file and leaves it, whatever the
        // ledger holds by then.
        let bytes = try Data(contentsOf: f.fileURL)
        try f.addUsage(day: "2026-09-18", session: "c", tokens: 1_000)
        var nextLaunch = Set<String>()
        XCTAssertEqual(f.check(&nextLaunch), SavedWeekLedgerCheck.Outcome())
        XCTAssertEqual(nextLaunch, [Self.name])
        XCTAssertEqual(try Data(contentsOf: f.fileURL), bytes)
    }

    /// A week the ledger reaches back to and holds nothing for had no usage:
    /// the zero is real, and sessions that used nothing are not usage.
    func testAZeroWeekTheLedgerReachesBackToIsARealZero() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.addUsage(day: "2026-09-08", session: "earlier", tokens: 40)
        try f.save(tokens: 0, sessions: 56, entries: [Self.entry("idle-1", tokens: 0), Self.entry("idle-2", tokens: 0)])

        var settled = Set<String>()
        XCTAssertEqual(f.check(&settled).rebuilt, [Self.name])
        let saved = try f.read()
        XCTAssertEqual(saved["totalTokens"] as? Int, 0)
        XCTAssertEqual(saved["totalSessionCount"] as? Int, 0)
        XCTAssertEqual(saved[SavedWeekLedgerCheck.key] as? String, SavedWeekLedgerCheck.ledgerValue)
        XCTAssertEqual((saved["sessionSummaries"] as? [Any])?.count, 2, "the entries are never changed")

        let row = HistoryToolRow(tool: "claude", tokens: 0, costUSD: "0.00", sessions: 0, activeSeconds: 0)
            .applying(ledgerCheck: saved[SavedWeekLedgerCheck.key] as? String)
        XCTAssertEqual(row.tokens, 0, "a real zero reads as zero")
        XCTAssertEqual(row.activeSeconds, 0)
        XCTAssertNil(row.unavailableReason)
    }

    // MARK: Unknown, never zero

    /// Sessions ran, the file says 0 tokens, and the ledger does not hold
    /// that week. Nothing says what the week used: it is marked unknown, its
    /// numbers are not touched, and it is rebuilt if the ledger later holds it.
    func testAZeroWeekTheLedgerDoesNotHoldReadsAsUnknown() throws {
        let f = try Fixture()
        defer { f.remove() }
        // The ledger's record starts after the week.
        try f.addUsage(day: "2026-10-01", session: "later", tokens: 40)
        try f.save(tokens: 0, sessions: 3, entries: [])

        var settled = Set<String>()
        let outcome = f.check(&settled)
        XCTAssertEqual(outcome.unknown, [Self.name])
        XCTAssertEqual(outcome.rebuilt, [])
        XCTAssertEqual(settled, [Self.name], "not read again on every round")
        var saved = try f.read()
        XCTAssertEqual(saved[SavedWeekLedgerCheck.key] as? String, SavedWeekLedgerCheck.unknownValue)
        XCTAssertEqual(saved["totalTokens"] as? Int, 0)
        XCTAssertEqual(saved["totalSessionCount"] as? Int, 3)

        // Unknown is written once: the next launch looks again and leaves it.
        let bytes = try Data(contentsOf: f.fileURL)
        var nextLaunch = Set<String>()
        XCTAssertEqual(f.check(&nextLaunch), SavedWeekLedgerCheck.Outcome())
        XCTAssertEqual(try Data(contentsOf: f.fileURL), bytes)

        // The ledger gets the week (an imported backup, a transcript found):
        // nothing changes within this launch, and the next one rebuilds it.
        try f.addUsage(day: "2026-09-16", session: "found", tokens: 77)
        XCTAssertEqual(f.check(&nextLaunch), SavedWeekLedgerCheck.Outcome())
        var laterLaunch = Set<String>()
        XCTAssertEqual(f.check(&laterLaunch).rebuilt, [Self.name])
        saved = try f.read()
        XCTAssertEqual(saved["totalTokens"] as? Int, 77)
        XCTAssertEqual(saved["totalSessionCount"] as? Int, 1)
        XCTAssertEqual(saved[SavedWeekLedgerCheck.key] as? String, SavedWeekLedgerCheck.ledgerValue)
    }

    /// The file's own entries hold tokens while its total says 0, and the
    /// ledger has no day of that week: the zero is known to be wrong and the
    /// ledger cannot say what is right.
    func testAZeroTotalBesideEntriesWithTokensIsUnknownWithoutTheLedgersWeek() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.addUsage(day: "2026-09-08", session: "earlier", tokens: 40)
        try f.save(tokens: 0, sessions: 1, entries: [Self.entry("worked", tokens: 500)])
        var settled = Set<String>()
        XCTAssertEqual(f.check(&settled).unknown, [Self.name])
        XCTAssertEqual(try f.read()["totalTokens"] as? Int, 0)
    }

    /// A zero week with no trace of a session, before the ledger's record:
    /// nothing ran as far as anything shows. The file is not touched.
    func testAZeroWeekWithNoSessionAtAllIsLeftAsItIs() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.save(tokens: 0, sessions: 0, entries: [])
        let bytes = try Data(contentsOf: f.fileURL)
        var settled = Set<String>()
        XCTAssertEqual(f.check(&settled), SavedWeekLedgerCheck.Outcome())
        XCTAssertEqual(settled, [Self.name])
        XCTAssertEqual(try Data(contentsOf: f.fileURL), bytes)
    }

    // MARK: Weeks that are not zero

    /// A week saved by the fixed rollover (#143) holds the sessions
    /// visualizer listed. The ledger read every transcript: its totals are
    /// the week's, and the entries stay as they were saved.
    func testAWeekSavedByTheFixedRolloverTakesTheLedgersTotalsAndKeepsItsEntries() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.save(tokens: 100, sessions: 1, activeTime: 60, entries: [Self.entry("a", tokens: 100)], marked: true)
        let before = try f.read()

        // The ledger holds nothing for that week: the saved week stands, and
        // is looked at again at the next launch.
        var firstLaunch = Set<String>()
        let bytes = try Data(contentsOf: f.fileURL)
        XCTAssertEqual(f.check(&firstLaunch), SavedWeekLedgerCheck.Outcome())
        XCTAssertEqual(firstLaunch, [Self.name])
        XCTAssertEqual(try Data(contentsOf: f.fileURL), bytes)
        var settled = Set<String>()

        try f.addUsage(day: "2026-09-15", session: "a", tokens: 100)
        try f.addUsage(day: "2026-09-19", session: "a", tokens: 25)   // resumed after its entry was saved
        try f.addUsage(day: "2026-09-19", session: "unlisted", tokens: 125)
        XCTAssertEqual(f.check(&settled).rebuilt, [Self.name])
        let saved = try f.read()
        XCTAssertEqual(saved["totalTokens"] as? Int, 250)
        XCTAssertEqual(saved["totalSessionCount"] as? Int, 2)
        XCTAssertEqual(saved["totalActiveTime"] as? Double, 60, "the saved active time stays")
        XCTAssertEqual(saved[CLILedgerLegacyWeeks.transcriptLedgerMarkerKey] as? Bool, true)
        XCTAssertEqual(saved["sessionSummaries"] as? NSArray, before["sessionSummaries"] as? NSArray)
        XCTAssertEqual(saved["weekStart"] as? Double, before["weekStart"] as? Double)
    }

    /// The ledger's totals, written to the file, are not imported back as an
    /// old over-counted week: the file is a fallback only, uncorrected, and
    /// never stands in for the transcripts its totals were read from.
    func testAWeekWithTheLedgersTotalsIsOnlyAFallbackForTheLedger() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.addUsage(day: "2026-09-15", session: "a", tokens: 250)
        try f.save(tokens: 0, sessions: 0, entries: [])
        XCTAssertFalse(CLILedgerLegacyWeeks.isFallbackOnly(try Data(contentsOf: f.fileURL)))
        var settled = Set<String>()
        XCTAssertEqual(f.check(&settled).rebuilt, [Self.name])
        let bytes = try Data(contentsOf: f.fileURL)
        XCTAssertTrue(CLILedgerLegacyWeeks.isFallbackOnly(bytes))
        XCTAssertFalse(CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(bytes), "who saved the week is kept")
        XCTAssertNil(CLILedgerLegacyWeeks.options(for: .claudeCode, archive: bytes).correction)

        let outcome = CLILedgerLegacyWeeks.importArchive(directory: f.weeks, lane: .claudeCode,
                                                         installationID: f.installation, store: f.store, importedAtMs: 2)
        XCTAssertEqual(outcome.failed, [])
        XCTAssertEqual(outcome.weeksStandingInForTranscripts, [])
        let weekFacts = try f.store.query(
            UsageLedgerFilter(grain: .week, periodFrom: Self.week, periodTo: Self.week,
                              measurementSources: [UsageLedgerLegacyLane.claude.measurementSource]),
            grouping: [.harness], limit: 5
        ).aggregates
        XCTAssertEqual(weekFacts.first?.counters.totalTokens ?? 0, 250, "the fallback holds the total as it is, not divided")
        // The week's own total is still read from its days, once.
        XCTAssertEqual(try LedgerWeeklyTotals.read(store: f.store, weekKey: Self.week, installationID: f.installation)[.claude]?.tokens, 250)
    }

    /// A week from before the ledger, with totals of its own, is not a week
    /// the bug could have written: never changed, whatever the ledger holds.
    func testAWeekFromBeforeTheLedgerWithItsOwnTotalsIsNeverChanged() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.addUsage(day: "2026-09-15", session: "a", tokens: 100)
        try f.save(tokens: 500, sessions: 4, entries: [Self.entry("a", tokens: 500)])
        let bytes = try Data(contentsOf: f.fileURL)
        var settled = Set<String>()
        XCTAssertEqual(f.check(&settled), SavedWeekLedgerCheck.Outcome())
        XCTAssertEqual(settled, [Self.name])
        XCTAssertEqual(try Data(contentsOf: f.fileURL), bytes)
    }

    /// Another Mac's usage in the same ledger is not this Mac's week.
    func testOnlyThisMacsUsageCounts() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.store.registerInstallation(installationID: "other-mac", machineID: "other-machine", createdAtMs: 1)
        try f.addUsage(day: "2026-09-15", session: "theirs", tokens: 9_000, installation: "other-mac")
        try f.addUsage(day: "2026-09-15", session: "mine", tokens: 11)
        try f.save(tokens: 0, sessions: 0, entries: [])
        var settled = Set<String>()
        XCTAssertEqual(f.check(&settled).rebuilt, [Self.name])
        XCTAssertEqual(try f.read()["totalTokens"] as? Int, 11)
        XCTAssertEqual(try f.read()["totalSessionCount"] as? Int, 1)
    }

    // MARK: The rule on its own

    func testTheDecisionTable() {
        typealias Check = SavedWeekLedgerCheck
        func saved(tokens: Int = 0, sessions: Int = 0, activeTime: Double = 0, entryCount: Int = 0, entryTokens: Int = 0,
                   entryActiveTime: Double = 0, marked: Bool = false, check: String? = nil) -> Check.SavedWeek {
            Check.SavedWeek(tokens: tokens, sessions: sessions, activeTime: activeTime, entryCount: entryCount,
                            entryTokens: entryTokens, entryActiveTime: entryActiveTime,
                            writtenAlongsideTranscriptLedger: marked, check: check)
        }
        let holds = Check.LedgerWeek(hasDayFacts: true, reachesBack: true, tokens: 900, costUSD: 4.5, costIsKnown: false, sessions: 7)
        let nothing = Check.LedgerWeek(hasDayFacts: false, reachesBack: false)
        let reaches = Check.LedgerWeek(hasDayFacts: false, reachesBack: true)

        XCTAssertEqual(Check.decide(saved: saved(entryActiveTime: 30), ledger: holds),
                       .ledger(.init(tokens: 900, costUSD: 4.5, costIsKnown: false, sessions: 7, activeTime: 30)),
                       "no saved active time: the entries' is the only measure")
        XCTAssertEqual(Check.decide(saved: saved(tokens: 10, marked: true), ledger: holds),
                       .ledger(.init(tokens: 900, costUSD: 4.5, costIsKnown: false, sessions: 7, activeTime: 0)))
        XCTAssertEqual(Check.decide(saved: saved(tokens: 10), ledger: holds), .leave)
        XCTAssertEqual(Check.decide(saved: saved(check: Check.ledgerValue), ledger: holds), .leave)
        XCTAssertEqual(Check.decide(saved: saved(tokens: 10, marked: true), ledger: reaches), .leave)
        XCTAssertEqual(Check.decide(saved: saved(sessions: 5), ledger: reaches),
                       .ledger(.init(tokens: 0, costUSD: 0, costIsKnown: true, sessions: 0, activeTime: 0)))
        XCTAssertEqual(Check.decide(saved: saved(sessions: 5), ledger: nothing), .unknown)
        XCTAssertEqual(Check.decide(saved: saved(entryCount: 1), ledger: nothing), .unknown)
        XCTAssertEqual(Check.decide(saved: saved(entryCount: 1, entryTokens: 8), ledger: reaches), .unknown)
        XCTAssertEqual(Check.decide(saved: saved(sessions: 5, check: Check.unknownValue), ledger: nothing), .leave)
        XCTAssertEqual(Check.decide(saved: saved(sessions: 5, check: Check.unknownValue), ledger: holds),
                       .ledger(.init(tokens: 900, costUSD: 4.5, costIsKnown: false, sessions: 7, activeTime: 0)))
        XCTAssertEqual(Check.decide(saved: saved(), ledger: nothing), .leave)
    }

    // MARK: What `history` shows

    func testHistoryShowsAnUnknownWeekWithoutNumbersAndSaysWhy() throws {
        let saved = HistoryToolRow(tool: "claude", tokens: 0, costUSD: "0.00", sessions: 3, activeSeconds: 0)
        let unknown = saved.applying(ledgerCheck: SavedWeekLedgerCheck.unknownValue)
        XCTAssertNil(unknown.tokens)
        XCTAssertNil(unknown.costUSD)
        XCTAssertNil(unknown.sessions)
        XCTAssertNil(unknown.activeSeconds)
        XCTAssertEqual(unknown.unavailableReason, SavedWeekLedgerCheck.unknownReason)

        let json = unknown.json
        XCTAssertTrue(json["tokens"] is NSNull)
        XCTAssertEqual(json["unavailableReason"] as? String, SavedWeekLedgerCheck.unknownReason)
        XCTAssertEqual(HistoryToolRow(json: json), unknown)
        // An answer from before this field still reads.
        var older = saved.json
        older.removeValue(forKey: "unavailableReason")
        XCTAssertEqual(HistoryToolRow(json: older), saved)

        let text = VisualizerCLIRender.history(
            HistoryResult(weeks: [HistoryWeek(weekId: Self.week, weekStart: nil, tools: [unknown])], unavailableReason: nil),
            VisualizerCLIRender.Style(now: Date(timeIntervalSince1970: 0), timeZone: TimeZone(identifier: "UTC")!)
        )
        XCTAssertTrue(text.contains("claude: " + SavedWeekLedgerCheck.unknownReason), text)
        XCTAssertFalse(text.contains(" 0 "), "no zero for an unknown week: \(text)")

        // Totals from the ledger with no saved active time: the tokens are
        // known, the active time is not measured, so it is not zero seconds.
        let rebuilt = HistoryToolRow(tool: "claude", tokens: 250, costUSD: "1.00", sessions: 2, activeSeconds: 0)
            .applying(ledgerCheck: SavedWeekLedgerCheck.ledgerValue)
        XCTAssertEqual(rebuilt.tokens, 250)
        XCTAssertEqual(rebuilt.sessions, 2)
        XCTAssertNil(rebuilt.activeSeconds)
        XCTAssertNil(rebuilt.unavailableReason)
        XCTAssertEqual(HistoryToolRow(tool: "claude", tokens: 250, costUSD: "1.00", sessions: 2, activeSeconds: 90)
            .applying(ledgerCheck: SavedWeekLedgerCheck.ledgerValue).activeSeconds, 90)
        // A week that was never checked reads exactly as before.
        XCTAssertEqual(saved.applying(ledgerCheck: nil), saved)
    }

    // MARK: A copy of a real data folder (opt-in)

    /// `VISUALIZER_SAVED_WEEKS_COPY=<folder>`: a COPY of a data folder
    /// (`usage-ledger.db` and `weekly-reports/`). The check runs on the copy
    /// and rewrites it. Prints counts only, never a name.
    func testACopiedDataFolderWhenExplicitlyRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["VISUALIZER_SAVED_WEEKS_COPY"], !path.isEmpty else {
            throw XCTSkip("a copied data folder is opt-in")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let weeks = folder.appendingPathComponent("weekly-reports", isDirectory: true)
        let store = try UsageLedgerStore.openReadOnly(path: folder.appendingPathComponent("usage-ledger.db").path)
        defer { store.close() }
        let installation = try XCTUnwrap(try store.metadataValue(forKey: "local_installation_id"))
        func totals() throws -> [String: (tokens: Int, sessions: Int, check: String?)] {
            var result: [String: (tokens: Int, sessions: Int, check: String?)] = [:]
            for name in try FileManager.default.contentsOfDirectory(atPath: weeks.path).sorted() where name.hasSuffix(".json") {
                let object = try XCTUnwrap(try JSONSerialization.jsonObject(
                    with: Data(contentsOf: weeks.appendingPathComponent(name))) as? [String: Any])
                result[name] = (object["totalTokens"] as? Int ?? -1, object["totalSessionCount"] as? Int ?? -1,
                                object[SavedWeekLedgerCheck.key] as? String)
            }
            return result
        }
        let before = try totals()
        var settled = Set<String>()
        let started = Date()
        let outcome = SavedWeekLedgerCheck.checkClaudeWeeks(directory: weeks, store: store, installationID: installation,
                                                            settled: &settled)
        let seconds = Date().timeIntervalSince(started)
        let after = try totals()
        print("saved weeks: \(before.count), rebuilt \(outcome.rebuilt.count), unknown \(outcome.unknown.count), "
              + "failed \(outcome.failed.count), \(String(format: "%.2f", seconds)) s")
        for name in before.keys.sorted() where before[name]! != after[name]! || outcome.unknown.contains(name) {
            print("  \(name.dropLast(5)): tokens \(before[name]!.tokens) -> \(after[name]!.tokens), "
                  + "sessions \(before[name]!.sessions) -> \(after[name]!.sessions), \(after[name]!.check ?? "-")")
        }
        XCTAssertEqual(outcome.failed, [])
        for name in outcome.rebuilt {
            let week = String(name.dropLast(5))
            let ledger = try LedgerWeeklyTotals.readComplete(store: store, weekKey: week, installationID: installation,
                                                             only: .claude)
            let span = try XCTUnwrap(UsageLedgerWeekSpan(weekKey: week))
            if try store.hasDayFacts(installationID: installation, harness: .claudeCode, week: span) {
                XCTAssertEqual(after[name]?.tokens, ledger?.tokens, week)
                XCTAssertEqual(after[name]?.sessions, ledger?.sessionCount, week)
            } else {
                XCTAssertEqual(after[name]?.tokens, 0, week)
            }
        }
        var again = Set<String>()
        XCTAssertEqual(SavedWeekLedgerCheck.checkClaudeWeeks(directory: weeks, store: store, installationID: installation,
                                                             settled: &again).rebuilt, [], "once")
    }

    // MARK: Fixture

    private static func entry(_ id: String, tokens: Int) -> SessionSummary {
        SessionSummary(id: id, displayName: "project", startedAt: Date(timeIntervalSince1970: 1_789_000_000),
                       finishedAt: nil, tokens: tokens, cost: 0.125, activeTime: 12.5, cacheCreation: 0, cacheRead: 0,
                       inputTokens: nil, hookBlocks: 0, compactions: 0, toolCounts: [:], turnCount: 1,
                       peakContextUsed: nil, peakContextTotal: nil)
    }

    private final class Fixture {
        let folder: URL
        let weeks: URL
        let store: UsageLedgerStore
        let installation: String
        private var events = 0

        var fileURL: URL { weeks.appendingPathComponent(SavedWeekLedgerCheck234Tests.name) }
        var reportURL: URL { weeks.appendingPathComponent("\(SavedWeekLedgerCheck234Tests.week).md") }

        init() throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("saved-week-234-\(UUID().uuidString)", isDirectory: true)
            weeks = folder.appendingPathComponent("weekly-reports", isDirectory: true)
            try FileManager.default.createDirectory(at: weeks, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
            installation = try store.adoptLocalInstallation(proposedInstallationID: "visualizer-test-234",
                                                            machineID: "visualizer-test-234-machine", createdAtMs: 1)
        }

        func remove() {
            store.close()
            try? FileManager.default.removeItem(at: folder)
        }

        /// One day fact of a Claude Code transcript, as the ledger's own
        /// reader writes it.
        func addUsage(day: String, session: String, parent: String? = nil, tokens: Int64,
                      installation other: String? = nil) throws {
            events += 1
            // Noon UTC is that same day in every accounting zone the tests run in.
            let noon = try XCTUnwrap(ISO8601DateFormatter().date(from: "\(day)T12:00:00Z"))
            let atMs = Int64(noon.timeIntervalSince1970 * 1000)
            let fact = UsageLedgerFact(
                installationID: other ?? installation, measurementSource: CLILedgerMeasurementSource.claudeCode,
                sourceEventID: "event-\(events)", sourceRevision: 0, harness: .claudeCode,
                parentSessionID: parent, childSessionID: session, provider: "synthetic", model: "synthetic",
                billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: tokens), money: [], sourceAtMs: atMs, observedAtMs: atMs)
            _ = try store.apply(facts: [fact], cursors: [])
        }

        /// A saved week in the app's archive shape. `marked` is what the
        /// fixed rollover writes; older builds wrote no marker.
        func save(tokens: Int, sessions: Int, activeTime: Double = 0, entries: [SessionSummary],
                  marked: Bool = false) throws {
            let week = SavedWeekLedgerCheck234Tests.week
            let monday = try XCTUnwrap(AccountingCalendar.mondayStart(forWeekKey: week))
            var object: [String: Any] = [
                "weekId": week, "weekStart": monday.timeIntervalSinceReferenceDate,
                "totalTokens": tokens, "totalActiveTime": activeTime, "totalCost": 0,
                "totalSessionCount": sessions, "peakConcurrentSessions": 1, "totalHookBlocks": 0,
                "totalSubagentsSpawned": 0, "totalCacheCreation": 0, "totalCacheRead": 0, "totalCompactions": 0,
                "toolCountsAggregate": [String: Int](),
                "sessionSummaries": try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries)),
            ]
            if marked { object[CLILedgerLegacyWeeks.transcriptLedgerMarkerKey] = true }
            try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: fileURL)
        }

        func saveReport(tokens: Int, sessions: Int) throws {
            let monday = try XCTUnwrap(AccountingCalendar.mondayStart(forWeekKey: SavedWeekLedgerCheck234Tests.week))
            XCTAssertEqual(WeeklyReportBuilder.fileName(weekStart: monday), reportURL.lastPathComponent)
            let text = WeeklyReportBuilder.markdown(
                provider: .claude, weekStart: monday, tokens: tokens, activeTime: 0, cost: 0,
                totalSessionCount: sessions, peakConcurrentSessions: 0, totalHookBlocks: 0, totalSubagentsSpawned: 0,
                totalCompactions: 0, totalCacheCreation: 0, totalCacheRead: 0, toolCountsAggregate: [:], summaries: [])
            try Data(text.utf8).write(to: reportURL)
        }

        func read() throws -> [String: Any] {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        }

        func check(_ settled: inout Set<String>) -> SavedWeekLedgerCheck.Outcome {
            SavedWeekLedgerCheck.checkClaudeWeeks(directory: weeks, store: store, installationID: installation,
                                                  settled: &settled)
        }
    }
}
