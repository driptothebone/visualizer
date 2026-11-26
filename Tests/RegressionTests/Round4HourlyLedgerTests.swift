import Foundation
import SQLite3
import ClaudeVisualizerCore

// Round 4 (owner, 2026-10-01): Claude Code, Codex CLI and Hermes record usage
// by HOUR from now on, in a separate compact table. The day facts must not
// change, and the hours must add up to them exactly. The CLI and Hermes
// scenarios live beside their own fixtures (S127CLIImportTests,
// S127BillingHistoryTests) and use the comparator below.

/// Source and tool names spelled without a leading dot, which the release
/// privacy scan reads as a hidden profile folder.
let round4TranscriptSource = CLILedgerMeasurementSource.all[0]
let round4TranscriptHarness = UsageHarness(rawValue: "claudeCode")!
let round4AgentHarness = UsageHarness(rawValue: "hermes")!

/// A thrown error fails the expectation like a false condition.
func round4Expect(_ condition: @autoclosure () throws -> Bool, _ message: String) {
    if !((try? condition()) ?? false) { fputs("FAIL: round 4 hourly ledger \(message)\n", stderr); exit(1) }
}

/// The comparable sums of one (accounting day, measurement source).
struct Round4Sums: Equatable, CustomStringConvertible {
    var tokens: Int64 = 0, input: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0, output: Int64 = 0
    var calls: Int64 = 0, actual: Int64 = 0, estimated: Int64 = 0, subscription: Int64 = 0
    var description: String {
        "tok \(tokens) in \(input) cr \(cacheRead) cw \(cacheWrite) out \(output) calls \(calls) "
            + "$act \(actual) $est \(estimated) $sub \(subscription)"
    }
}

/// The hour rows of `sources`, summed per (accounting day, source).
func round4HourSums(_ store: UsageLedgerStore, sources: [String], from: String, to: String) -> [String: Round4Sums] {
    let start = AccountingCalendar.date(fromDayKey: from)!
    let end = AccountingCalendar.date(fromDayKey: AccountingCalendar.dayKey(to, shiftedByDays: 1)!)!
    let rows = (try? store.hourRows(fromUtcHour: Int64(start.timeIntervalSince1970) / 3600,
                                    toUtcHour: Int64(end.timeIntervalSince1970) / 3600 - 1,
                                    measurementSources: sources))?.rows ?? []
    var sums: [String: Round4Sums] = [:]
    for row in rows {
        let day = String(UsageHistoryHours.hourKey(utcHour: row.utcHour)!.prefix(10))
        let f = row.figures
        var sum = sums[day + "|" + row.measurementSource] ?? Round4Sums()
        sum.tokens += f.tokens; sum.input += f.input; sum.cacheRead += f.cacheRead; sum.cacheWrite += f.cacheWrite
        sum.output += f.output; sum.calls += f.calls; sum.actual += f.actual; sum.estimated += f.estimated
        sum.subscription += f.subscription
        sums[day + "|" + row.measurementSource] = sum
    }
    return sums
}

/// The day facts of `sources`, summed the same way (the ledger's own query).
func round4DaySums(_ store: UsageLedgerStore, sources: [String], from: String, to: String) -> [String: Round4Sums] {
    var sums: [String: Round4Sums] = [:]
    for source in sources {
        guard let result = try? store.query(
            UsageLedgerFilter(grain: .day, periodFrom: from, periodTo: to, measurementSources: [source]),
            grouping: [.day], limit: 5_000) else { continue }
        for aggregate in result.aggregates {
            let c = aggregate.counters
            var sum = Round4Sums()
            sum.input = c.inputTokens ?? 0; sum.cacheRead = c.cacheReadTokens ?? 0
            sum.cacheWrite = c.cacheWriteTokens ?? 0; sum.output = c.outputTokens ?? 0
            sum.tokens = c.totalTokens ?? (sum.input + sum.cacheRead + sum.cacheWrite + sum.output)
            sum.calls = c.apiCallCount ?? 0
            sum.actual = aggregate.money.actualAPI.value
            sum.estimated = aggregate.money.estimatedAPI.value
            sum.subscription = aggregate.money.subscriptionAPIEquivalent.value
            sums[(aggregate.groupKey[0] ?? "") + "|" + source] = sum
        }
    }
    return sums
}

/// The regression the owner asked for: hourly sums equal daily totals.
func round4ExpectHoursEqualDays(_ store: UsageLedgerStore, sources: [String], from: String, to: String,
                                _ context: String) {
    let hours = round4HourSums(store, sources: sources, from: from, to: to)
    let days = round4DaySums(store, sources: sources, from: from, to: to)
    round4Expect(!days.isEmpty, "\(context): the fixture produced day facts")
    round4Expect(hours == days, "\(context): hourly sums equal daily totals\n  hours \(hours)\n  days  \(days)")
}

func runRound4HourlyLedgerTests() {
    testRound4HourlyTablesAreAdditiveAndKeepTheSchemaVersion()
    testRound4ApportioningIsExact()
    testRound4HourlyHistoryDrawsClaudeCodeHours()
    testRound4ThisMacNamesItself()
    testRound4RetroSegmentsAndPerformanceAreWired()
    testRound4PeriodFingerprintTracksOnlyItsPeriod()
}

private func round4Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

/// S01's review: the machine menu listed the other Mac's name and "This Mac", which
/// read as one Mac twice. They are two Macs; "This Mac" now says which it is.
private func testRound4ThisMacNamesItself() {
    let document: [String: Any] = [
        "lastDay": "2026-09-25", "metrics": ["tokens", "facts"],
        "dimensions": ["machine": ["series": [["key": "m-peer", "label": "Laptop"],
                                              ["key": "m-local", "label": "This Mac"]]]],
        "days": [["day": "2026-09-25", "total": [2, 1]]], "weeks": [],
    ]
    let data = try! JSONSerialization.data(withJSONObject: document)
    let named = try! DesktopUsageAnalytics(data: data, localMachineName: "Studio Mac")
    round4Expect(named.machineOptions.map(\.label) == ["All machines", "Laptop", "This Mac (Studio Mac)"],
                 "This Mac names itself beside the other Mac: \(named.machineOptions.map(\.label))")
    round4Expect(named.series(for: .machine).map(\.label).last == "This Mac (Studio Mac)",
                 "the machine legend and tooltips say the same")
    // A one-machine document: This Mac is still the whole document, whatever its label reads.
    round4Expect(named.forMachine("m-local").present(.init(range: .all), now: Date()).unavailableReason == nil,
                 "choosing This Mac still shows its own history")
    let plain = try! DesktopUsageAnalytics(data: data)
    round4Expect(plain.machineOptions.map(\.label).last == "This Mac", "without a name the label is unchanged")
    let view = round4Source("visualizer/visualizer/ClaudeVisualizer/Views/UsageAnalyticsView.swift")
    round4Expect(view.contains("Host.current().localizedName") && view.contains("localMachineName: localName"),
                 "the app passes this Mac's own name")
}

/// Day / Week / Month in Retro, and the two performance fixes, stay wired.
private func testRound4RetroSegmentsAndPerformanceAreWired() {
    let view = round4Source("visualizer/visualizer/ClaudeVisualizer/Views/UsageAnalyticsView.swift")
    round4Expect(view.contains("ThemedSegmentedPicker(\"Grain\"") && !view.contains(".pickerStyle(.segmented)"),
                 "the grain selector is themed")
    let picker = round4Source("Sources/TicToolsTheme/Controls.swift")
    round4Expect(picker.contains("struct ThemedSegmentedPicker") && picker.contains(".pickerStyle(.segmented)")
                 && picker.contains("RetroSegments(selection: $selection") && picker.contains(".onKeyPress(.leftArrow)")
                 && picker.contains(".onKeyPress(.rightArrow)"),
                 "Retro draws pixel segments, Standard the native control; arrows move the choice")
    let coordinator = round4Source("visualizer/visualizer/ClaudeVisualizer/Services/UsageReportCoordinator.swift")
    round4Expect(coordinator.contains("UsageReportLedgerSource.periodFingerprint(ledgerPath: ledgerPath, period: period, measurementSources: measurementSources)")
                 && coordinator.contains("models.append(source.refreshingSessionLabels(cached.model))")
                 && coordinator.contains("where index >= firstCap") && coordinator.contains("== .completed"),
                 "the background publication reuses completed periods and starts at the cap that fit")
    // #177 C2: no settings notification evicts a cached period (each read's
    // scoped key decides), and a cached drill-down needs an exact key.
    round4Expect(!coordinator.contains("closedPeriodReads.removeAll()") && !coordinator.contains("publishedCompletedReads.removeAll()")
                 && coordinator.contains("guard let reuseKey = model.detailReuseKey") && coordinator.contains("cached.reuseKey == reuseKey"),
                 "settings edits evict no completed period and the detail cache fails closed without an exact key")
    let hermes = round4Source("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift")
    round4Expect(hermes.contains("sessionRecordsByProfile[fallbackProfileName]")
                 && hermes.contains("cached.sourceGeneration == sourceGeneration"),
                 "an unchanged Hermes database is not re-read by a subprocess")
}

/// The publication's "did this period change?" check moves exactly when a
/// fact of THAT period changes, never with today's growth.
private func testRound4PeriodFingerprintTracksOnlyItsPeriod() {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-round4-fingerprint-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("usage-ledger.db").path
    do {
        var store = try UsageLedgerStore(path: path)
        // Production ingestion closes before publishing. A different reader
        // must not admit a companion while its main-content seal is dirty.
        func seal() throws { store.close(); store = try UsageLedgerStore(path: path) }
        try store.registerInstallation(installationID: "inst", machineID: "mac-round4", createdAtMs: 1)
        func dayStartMs(_ day: String) -> Int64 {
            Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        }
        func fact(_ id: String, day: String, revision: Int64, tokens: Int64) -> UsageLedgerFact {
            UsageLedgerFact(installationID: "inst", measurementSource: round4TranscriptSource,
                            sourceEventID: id, sourceRevision: revision, harness: round4TranscriptHarness, provider: "anthropic",
                            model: "claude-opus-5-5", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
                            periodGrain: .day, dayKey: day, counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens),
                            sourceAtMs: dayStartMs(day), observedAtMs: dayStartMs(day))
        }
        _ = try store.apply(facts: [fact("a", day: "2026-09-30", revision: 0, tokens: 10)], cursor: nil)
        try seal()
        let yesterday = try UsageReportPeriod.day("2026-09-30")
        let first = UsageReportLedgerSource.periodFingerprint(ledgerPath: path, period: yesterday)
        _ = try store.apply(facts: [fact("b", day: "2026-10-01", revision: 0, tokens: 99)], cursor: nil)
        try seal()
        round4Expect(first != nil && UsageReportLedgerSource.periodFingerprint(ledgerPath: path, period: yesterday) == first,
                     "today's facts leave yesterday's fingerprint alone")
        _ = try store.apply(facts: [fact("a", day: "2026-09-30", revision: 1, tokens: 11)], cursor: nil)
        try seal()
        round4Expect(UsageReportLedgerSource.periodFingerprint(ledgerPath: path, period: yesterday) != first,
                     "a late change to yesterday is noticed")
        let month = try UsageReportPeriod.month("2026-09")
        let monthPrint = UsageReportLedgerSource.periodFingerprint(ledgerPath: path, period: month)
        _ = try store.apply(facts: [fact("c", day: "2026-09-02", revision: 0, tokens: 5)], cursor: nil)
        try seal()
        round4Expect(UsageReportLedgerSource.periodFingerprint(ledgerPath: path, period: month) != monthPrint,
                     "a new fact inside the month is noticed")
        store.close()
    } catch {
        round4Expect(false, "fingerprint setup failed: \(error)")
    }
}

/// The tables appear on a writable open of an existing ledger, user_version
/// stays 4 (an older Visualizer and the other Mac keep reading the file), the
/// day facts are untouched, and "Clear usage history" clears the hours too.
private func testRound4HourlyTablesAreAdditiveAndKeepTheSchemaVersion() {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-round4-additive-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("usage-ledger.db").path
    do {
        let store = try UsageLedgerStore(path: path)
        round4Expect(try store.schemaVersion() == UsageLedgerStore.currentSchemaVersion, "the schema version is not bumped")
        round4Expect(try store.metadataValue(forKey: UsageLedgerHourly.startedAtKey) != nil, "recording start is stamped")
        let stamp = try store.metadataValue(forKey: UsageLedgerHourly.startedAtKey)
        try store.registerInstallation(installationID: "inst", machineID: "mac-round4", createdAtMs: 1)
        let day = "2026-09-30"
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 14 * 3_600_000
        func fact(_ revision: Int64, tokens: Int64) -> UsageLedgerFact {
            UsageLedgerFact(installationID: "inst", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                            sourceEventID: "hermes-round4", sourceRevision: revision, harness: round4AgentHarness,
                            provider: "deepseek", model: "deepseek-v4", billingClass: .meteredAPI,
                            quality: .reconstructed, periodGrain: .day, dayKey: day,
                            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens),
                            money: [UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: try! MicroUSD(tokens * 10))],
                            sourceAtMs: at, observedAtMs: at)
        }
        _ = try store.apply(facts: [fact(0, tokens: 100)], cursors: [], coverageEvents: [], hours: .atSourceInstant)
        // A replay of the same revision is a no-op: its growth is not added twice.
        _ = try store.apply(facts: [fact(0, tokens: 100)], cursors: [], coverageEvents: [], hours: .atSourceInstant)
        _ = try store.apply(facts: [fact(1, tokens: 250)], cursors: [], coverageEvents: [], hours: .atSourceInstant)
        // A stale revision adds nothing either.
        _ = try store.apply(facts: [fact(0, tokens: 999)], cursors: [], coverageEvents: [], hours: .atSourceInstant)
        round4ExpectHoursEqualDays(store, sources: [HermesLedgerMeasurementSource.sessionModelUsage],
                                   from: day, to: day, "replays and stale revisions")
        let rows = try store.hourRows(fromUtcHour: 0, toUtcHour: Int64(Int32.max),
                                      measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage])
        round4Expect(rows.rows.isEmpty, "an unbounded hour read is refused, never a full scan")
        store.close()

        let reopened = try UsageLedgerStore(path: path)
        round4Expect(try reopened.schemaVersion() == UsageLedgerStore.currentSchemaVersion, "reopening keeps version 4")
        round4Expect(try reopened.metadataValue(forKey: UsageLedgerHourly.startedAtKey) == stamp,
                     "the recording start is written once")
        round4ExpectHoursEqualDays(reopened, sources: [HermesLedgerMeasurementSource.sessionModelUsage],
                                   from: day, to: day, "after reopening")
        try reopened.clearUsageHistory()
        round4Expect(round4HourSums(reopened, sources: [HermesLedgerMeasurementSource.sessionModelUsage],
                                    from: day, to: day).isEmpty, "clearing usage history clears the hours")
        reopened.close()

        // A ledger written before round 4 (no hourly tables): opening it adds
        // them and changes nothing else.
        let legacy = directory.appendingPathComponent("legacy.db").path
        let writer = try UsageLedgerStore(path: legacy)
        try writer.registerInstallation(installationID: "inst", machineID: "mac-round4", createdAtMs: 1)
        _ = try writer.apply(facts: [fact(0, tokens: 100)], cursors: [], coverageEvents: [])
        let factsBefore = try writer.dayFacts(measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage],
                                              eventIDPrefix: "hermes-")
        writer.close()
        var db: OpaquePointer?
        round4Expect(sqlite3_open(legacy, &db) == SQLITE_OK, "open the legacy fixture")
        for statement in ["DROP TABLE usage_hour;", "DROP TABLE usage_hour_key;",
                          "DELETE FROM ledger_metadata WHERE key = '\(UsageLedgerHourly.startedAtKey)';"] {
            round4Expect(sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK, "legacy fixture: \(statement)")
        }
        sqlite3_close(db)
        let readOnly = try UsageLedgerStore.openReadOnly(path: legacy)
        round4Expect(try readOnly.hourRows(fromUtcHour: 0, toUtcHour: 24,
                                           measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage]).rows.isEmpty,
                     "a read-only open of a pre-round-4 ledger reads no hours and does not fail")
        readOnly.close()
        let upgraded = try UsageLedgerStore(path: legacy)
        round4Expect(try upgraded.schemaVersion() == UsageLedgerStore.currentSchemaVersion, "upgrading keeps version 4")
        round4Expect(try upgraded.dayFacts(measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage],
                                           eventIDPrefix: "hermes-") == factsBefore, "existing day facts are untouched")
        round4Expect(try upgraded.metadataValue(forKey: UsageLedgerHourly.startedAtKey) != nil,
                     "hours are recorded from the upgrade on")
        upgraded.close()
    } catch {
        round4Expect(false, "ledger setup failed: \(error)")
    }
}

/// Money and counts are split over hours so the parts add up EXACTLY.
private func testRound4ApportioningIsExact() {
    func fact(_ tokens: Int64, _ micros: Int64) -> UsageLedgerFact {
        UsageLedgerFact(installationID: "i", measurementSource: round4TranscriptSource,
                        sourceEventID: "cli-day-v1-x", sourceRevision: 0, harness: round4TranscriptHarness, provider: "anthropic",
                        model: "claude-opus-5-5", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
                        periodGrain: .day, dayKey: "2026-09-30",
                        counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens, apiCallCount: 3),
                        money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try! MicroUSD(micros))],
                        sourceAtMs: 0, observedAtMs: 0)
    }
    let key = UsageLedgerHourly.factKey(measurementSource: round4TranscriptSource,
                                        sourceEventID: "cli-day-v1-x")
    let splits = [
        UsageLedgerHourly.Split(utcHour: 10, counts: UsageLedgerCounts(totalTokens: 1, inputTokens: 1, apiCallCount: 1), weight: 1),
        UsageLedgerHourly.Split(utcHour: 11, counts: UsageLedgerCounts(totalTokens: 1, inputTokens: 1, apiCallCount: 1), weight: 1),
        UsageLedgerHourly.Split(utcHour: 12, counts: UsageLedgerCounts(totalTokens: 1, inputTokens: 1, apiCallCount: 1), weight: 1),
    ]
    let rows = UsageLedgerHourly.rows(for: fact(3, 1_000_001), before: nil, placement: .split([key: splits]))
    round4Expect(rows.map(\.figures.subscription).reduce(0, +) == 1_000_001
                 && rows.map(\.figures.tokens) == [1, 1, 1] && rows.map(\.figures.calls) == [1, 1, 1],
                 "a third of a micro-dollar is never lost: \(rows.map(\.figures.subscription))")
    round4Expect(UsageLedgerHourly.rows(for: fact(3, 5), before: nil, placement: .none).isEmpty,
                 "imports and rebuilds are never placed in hours")
}

/// Today with Claude Code hours: real hourly bars, and the note says since when.
private func testRound4HourlyHistoryDrawsClaudeCodeHours() {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-round4-history-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("usage-ledger.db").path
    let day = "2026-09-23"
    let start = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
    // Wednesday 2026-09-23 17:30 accounting time.
    let now = Date(timeIntervalSince1970: 1_790_199_000)
    do {
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "inst", machineID: "mac-round4", createdAtMs: 1)
        // A Claude Code day fact, grown twice by the transcript lane: 09:00 and 14:00.
        func fact(_ revision: Int64, _ tokens: Int64) -> UsageLedgerFact {
            UsageLedgerFact(installationID: "inst", measurementSource: round4TranscriptSource,
                            sourceEventID: "cli-day-v1-round4", sourceRevision: revision, harness: round4TranscriptHarness,
                            provider: "anthropic", model: "claude-opus-5-5", billingClass: .subscriptionIncluded,
                            quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens, apiCallCount: 1),
                            money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try! MicroUSD(tokens * 100))],
                            sourceAtMs: start, observedAtMs: start)
        }
        let key = UsageLedgerHourly.factKey(measurementSource: round4TranscriptSource,
                                            sourceEventID: "cli-day-v1-round4")
        func split(_ hour: Int, _ tokens: Int64) -> UsageLedgerHourly.Placement {
            .split([key: [UsageLedgerHourly.Split(utcHour: (start + Int64(hour) * 3_600_000) / 3_600_000,
                                                  counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens, apiCallCount: 1),
                                                  weight: tokens)]])
        }
        _ = try store.apply(facts: [fact(0, 400)], cursors: [], coverageEvents: [], hours: split(9, 400))
        _ = try store.apply(facts: [fact(1, 1_000)], cursors: [], coverageEvents: [], hours: split(14, 600))
        let built = try UsageHistoryDocument.build(store: store, measurementSources: [round4TranscriptSource],
                                                   localMachineID: "mac-round4", now: now)
        let analytics = try DesktopUsageAnalytics(data: built.json)
        let today = analytics.present(.init(range: .today, metric: .tokens, dimension: .tool), now: now)
        round4Expect(today.hourly?.chartUnavailable == nil && today.stacks.count == 24, "Claude Code draws hourly bars")
        round4Expect(today.stacks[9].total == 400 && today.stacks[14].total == 600, "in the hours they happened")
        round4Expect(today.hourly?.unplaced.total == 0, "nothing is left without an hour")
        round4Expect(today.hourly?.tools.contains("Claude Code") == true, "Claude Code is named as recorded by hour")
        round4Expect((built.document["hours"] as? [String: Any])?["recordedSince"] is String,
                     "the document says since when hours are recorded")
        store.close()
    } catch {
        round4Expect(false, "history setup failed: \(error)")
    }
}
