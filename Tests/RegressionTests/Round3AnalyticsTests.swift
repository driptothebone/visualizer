import Foundation
import ClaudeVisualizerCore

// Round 3 (owner, 2026-10-01 evening) — Analytics, Today / Yesterday:
// "why can't we keep the same view and just have a 24 hour action ... an
// hourly timeline with the usage of all the providers".
//
// 1. The ledger: only sources that write one fact per call, stamped with that
//    call's time (OpenCode), are placed in an hour; day accumulators (Claude
//    Code, Codex CLI, Hermes) never are. The history document carries the
//    covered days hour by hour.
// 2. The desktop presentation replays the web test's hourly fixture
//    (`dashboard/test_usage_history.mjs`) and expects the SAME answers.
// 3. The view keeps one chart and says why when it cannot draw hours.
// Registered from main.swift by `runRound3AnalyticsTests()`.

private func round3Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: round 3 analytics \(message)\n", stderr); exit(1) }
}

private func round3Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private enum Round3 {
    static let sources = ["claude-code.transcript_usage.v1", OpenCodeLedgerMeasurementSource.messageUsage]
    static let transcriptHarness = UsageHarness(rawValue: "claudeCode")!
    /// Wednesday 2026-09-23 17:30 New York (21:30 UTC).
    static let now = Date(timeIntervalSince1970: 1_790_199_000)

    static func instantMs(_ day: String, hour: Int, minute: Int = 10) -> Int64 {
        Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
            + Int64(hour) * 3_600_000 + Int64(minute) * 60_000
    }

    static func fact(_ event: String, source: String, harness: UsageHarness, provider: String, model: String,
                     billing: BillingClass, day: String, atMs: Int64, tokens: Int64, microUSD: Int64) -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: "inst-local", measurementSource: source, sourceEventID: event, sourceRevision: 0,
            harness: harness, provider: provider, model: model, billingClass: billing, quality: .exactSourceRecorded,
            periodGrain: .day, dayKey: day,
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2),
            money: [UsageLedgerMoneyAmount(kind: billing == .meteredAPI ? .estimatedAPI : .subscriptionAPIEquivalent,
                                           amount: try! MicroUSD(microUSD))],
            sourceAtMs: atMs, observedAtMs: atMs
        )
    }
}

func runRound3AnalyticsTests() {
    // --- 1. Which sources know the hour, and the document's hours ------------
    // Round 4: OpenCode's per-message facts carry a call's own time; Claude
    // Code, Codex CLI and Hermes are placed in hours by the hourly table.
    // Issue #5: Antigravity (T3 and CLI) also writes one fact per model call
    // at that call's time.
    round3Expect(UsageHistoryHours.factSources == [OpenCodeLedgerMeasurementSource.messageUsage,
                                                   AntigravityRoots.t3MeasurementSource,
                                                   AntigravityRoots.cliMeasurementSource]
                 && UsageHistoryHours.measurementSources == UsageHistoryHours.factSources + UsageLedgerHourly.measurementSources,
                 "OpenCode and Antigravity facts plus the hourly table's sources are hour-capable")
    round3Expect(UsageHistoryHours.hourKey(utcHour: 1_790_199_000 / 3600) == "2026-09-23T17",
                 "a UTC hour maps to its accounting hour (EDT, −4)")
    round3Expect(UsageHistoryHours.hourKey(utcHour: Int64(AccountingCalendar.date(fromDayKey: "2026-01-15")!
        .timeIntervalSince1970) / 3600 + 13) == "2026-01-15T13", "winter: EST, −5")
    round3Expect(UsageHistoryHours.days(endingAt: Round3.now) == ["2026-09-22", "2026-09-23"], "Yesterday and Today")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-round3-hours-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("usage-ledger.db").path
    let day = "2026-09-23"
    do {
        let writer = try UsageLedgerStore(path: path)
        try writer.registerInstallation(installationID: "inst-local", machineID: "mac-round3local",
                                        createdAtMs: 1_770_000_000_000)
        _ = try writer.apply(facts: [
            // Claude Code: one day total per session, stamped at the day's start.
            Round3.fact("cc-1", source: Round3.sources[0], harness: Round3.transcriptHarness, provider: "anthropic",
                        model: "claude-opus-5-5", billing: .subscriptionIncluded, day: day,
                        atMs: Round3.instantMs(day, hour: 0, minute: 0), tokens: 3_000, microUSD: 3_000_000),
            // OpenCode: one fact per message, at 09:10, 09:40 and 14:10.
            Round3.fact("oc-1", source: Round3.sources[1], harness: .opencode, provider: "deepseek",
                        model: "deepseek-v4", billing: .meteredAPI, day: day,
                        atMs: Round3.instantMs(day, hour: 9), tokens: 100, microUSD: 100_000),
            Round3.fact("oc-2", source: Round3.sources[1], harness: .opencode, provider: "deepseek",
                        model: "deepseek-v4", billing: .meteredAPI, day: day,
                        atMs: Round3.instantMs(day, hour: 9, minute: 40), tokens: 20, microUSD: 20_000),
            Round3.fact("oc-3", source: Round3.sources[1], harness: .opencode, provider: "deepseek",
                        model: "deepseek-v4", billing: .meteredAPI, day: day,
                        atMs: Round3.instantMs(day, hour: 14), tokens: 80, microUSD: 80_000),
        ], cursor: nil)
        writer.close()
    } catch {
        round3Expect(false, "ledger seed failed: \(error)")
    }
    let store: UsageLedgerStore
    let built: (document: [String: Any], json: Data)
    do {
        store = try UsageLedgerStore.openReadOnly(path: path)
        built = try UsageHistoryDocument.build(store: store, measurementSources: Round3.sources,
                                              localMachineID: "mac-round3local", now: Round3.now)
    } catch {
        round3Expect(false, "the history document builds from the seeded ledger: \(error)")
        return
    }
    defer { store.close() }
    let hours = built.document["hours"] as? [String: Any]
    let entries = hours?["entries"] as? [[String: Any]] ?? []
    round3Expect(hours?["days"] as? [String] == ["2026-09-22", "2026-09-23"], "the hours cover Yesterday and Today")
    round3Expect((hours?["tools"] as? [[String: Any]])?.compactMap { $0["label"] as? String }
                 == ["Antigravity", "Claude Code", "Codex CLI", "Hermes", "OpenCode"],
                 "the document names the tools placed by hour")
    round3Expect(entries.compactMap { $0["hour"] as? String } == ["2026-09-23T09", "2026-09-23T14"],
                 "OpenCode's messages land in their own hours: \(entries.compactMap { $0["hour"] as? String })")
    let metrics = built.document["metrics"] as? [String] ?? []
    let tokenIndex = metrics.firstIndex(of: "tokens") ?? 0
    func tokens(_ entry: [String: Any]) -> Double { ((entry["total"] as? [NSNumber])?[tokenIndex].doubleValue) ?? -1 }
    round3Expect(entries.map(tokens) == [120, 80], "two messages in the 09:00 hour sum; 14:00 holds one")
    let toolSeries = ((built.document["dimensions"] as? [String: Any])?["tool"] as? [String: Any])?["series"] as? [[String: Any]] ?? []
    let claudePosition = toolSeries.firstIndex { $0["key"] as? String == "claudeCode" }
    round3Expect(claudePosition != nil && entries.allSatisfy { entry in
        !((entry["tool"] as? [[NSNumber]]) ?? []).contains { $0.first?.intValue == claudePosition }
    }, "a Claude Code day total is never placed in an hour")
    round3Expect(built.json.count < UsageHistoryDocument.maximumBytes, "the document stays inside its bound")

    // The desktop reads that document: 24 columns for Today, Claude Code named.
    let analytics = try! DesktopUsageAnalytics(data: built.json)
    let today = analytics.present(.init(range: .today, metric: .tokens, dimension: .tool), now: Round3.now)
    round3Expect(today.stacks.count == 24 && today.hourly?.chartUnavailable == nil, "Today is 24 hourly columns")
    round3Expect(today.stacks[9].total == 120 && today.stacks[14].total == 80
                 && today.stacks[18].bucket.pending && !today.stacks[17].bucket.pending,
                 "hours after the file was written read as not read yet, never zero")
    round3Expect(today.headline == "3.2K", "the headline is the whole day: \(today.headline)")
    round3Expect(today.hourly?.unplaced.segments.map(\.label) == ["Claude Code"]
                 && today.hourly?.unplaced.total == 3_000, "the day's usage with no hour, per series")
    round3Expect(today.activity == "2 of 24 hours with usage", "activity counts hours: \(today.activity ?? "nil")")
    let yesterday = analytics.present(.init(range: .yesterday), now: Round3.now)
    round3Expect(yesterday.stacks.isEmpty && yesterday.hourly?.chartUnavailable == "No total at API prices recorded on this day.",
                 "a quiet covered day says so: \(yesterday.hourly?.chartUnavailable ?? "nil")")

    // --- 2. The web test's hourly fixture, the same answers -------------------
    let web = webHourlyFixture()
    typealias A = DesktopUsageAnalytics
    let sep22 = Date(timeIntervalSince1970: 1_790_115_600)  // Sep 22, 18:20 New York (22:20 UTC)
    let p = web.present(.init(range: .today, metric: .tokens), now: sep22)
    round3Expect(p.stacks.count == 24, "the same chart: 24 hourly columns")
    round3Expect(p.stacks.map(\.total).filter { $0 > 0 } == [120, 80], "hourly totals")
    round3Expect(p.stacks[9].bucket.label == "09:00", "hour label")
    round3Expect(A.tooltip(p.stacks[9], metric: .tokens).title == "Sep 22 · 09:00–10:00", "the tooltip names the hour")
    round3Expect(A.hourTitle("2026-09-22T23") == "Sep 22 · 23:00–00:00", "the last hour ends at midnight")
    round3Expect(p.stacks[9].segments.map(\.key) == ["deepseek"], "stacked by the grouping")
    round3Expect(!p.stacks[17].bucket.pending && p.stacks[18].bucket.pending, "17:00 read, 18:00 not yet")
    round3Expect(A.tooltip(p.stacks[18], metric: .tokens).emptyText == "Not read yet"
                 && A.tooltip(p.stacks[3], metric: .tokens).emptyText == "No usage", "empty hours say which")
    round3Expect(p.hourly?.unplaced.bucket.label == A.unplacedLabel
                 && p.hourly?.unplaced.segments.map { [$0.key, String($0.value)] } == [["anthropic", "300.0"]],
                 "what has no hour is day minus its hours, per series")
    round3Expect(p.stacks.reduce(0) { $0 + $1.total } + (p.hourly?.unplaced.total ?? 0) == 500,
                 "hours plus the unplaced row add up to the day")
    round3Expect(p.hourly?.notByHour.map(\.label) == ["Claude Code"], "not by the hour, by tool")
    round3Expect(p.notes.contains("Not by the hour: Claude Code 300. These tools keep one total per day, not the time of each call (only OpenCode records it); their usage is in the day's total and the table's \"Hour not recorded\" row."),
                 "the same note as the web: \(p.notes)")
    let sep21 = sep22.addingTimeInterval(-86_400)
    round3Expect(web.present(.init(range: .today, metric: .tokens), now: sep21).hourly?.chartUnavailable
                 == "No hourly bars for Sep 21: all of this day's tokens comes from tools that keep one total per day, not the time of each call.",
                 "a day with no hour-capable usage draws no empty chart")
    round3Expect(web.present(.init(range: .yesterday, metric: .tokens), now: sep21).hourly?.chartUnavailable
                 == "Hourly detail for Sep 20 is unavailable: the history file has hours for Sep 21 and Sep 22 only. It catches up at Visualizer's next history rebuild.",
                 "a day outside the hours says so")
    let old = webHourlyFixture(withHours: false).present(.init(range: .today, metric: .tokens), now: sep22)
    round3Expect(old.hourly?.chartUnavailable == "Hourly detail is unavailable: this history file predates it. It fills in after Visualizer's next history rebuild."
                 && old.hourly?.unplaced.total == 500 && old.headline == "500", "an older file: no hours, the whole day unplaced")
    // Round 4: the same "recorded since" wording as the web test.
    let recorded = webHourlyFixture(recordedSince: "2026-09-21T19")
    let since = recorded.present(.init(range: .today, metric: .tokens), now: sep22)
    round3Expect(since.hourly?.recordedSince == "Sep 21, 19:00"
                 && since.notes.contains("Not by the hour: Claude Code 300. Hours are recorded since Sep 21, 19:00; usage before that, and totals kept by day only, are in the day's total and the table's \"Hour not recorded\" row."),
                 "the since note matches the web: \(since.notes)")
    round3Expect(recorded.present(.init(range: .today, metric: .tokens), now: sep21).hourly?.chartUnavailable
                 == "No hourly bars for Sep 21: hours are recorded since Sep 21, 19:00, and none of this day's tokens has one.",
                 "the since reason matches the web")
    let week = web.present(.init(range: .sevenDays), now: sep22)
    round3Expect(week.hourly == nil && week.stacks.count == 7, "longer ranges are unchanged")

    // --- 3. The view: one chart, a stated reason, the table's unplaced row -----
    let view = round3Source("visualizer/visualizer/ClaudeVisualizer/Views/UsageAnalyticsView.swift")
    round3Expect(view.contains("} else if let message = p.hourly?.chartUnavailable {"), "the view says why instead of drawing zeros")
    // #210: the table has one row per series over the whole day, so the
    // usage without an hour is in its rows and they add up to the headline.
    round3Expect(view.contains("seriesTable(p)") && view.contains("p.table(limit:"), "the table lists the period's series")
    let todayRows = web.present(.init(range: .today, metric: .tokens), now: sep22)
    round3Expect(todayRows.ranked.reduce(0) { $0 + $1.value } == todayRows.rangeTotal,
                 "the day's rows include its usage without an hour: \(todayRows.ranked.map(\.value)) vs \(todayRows.rangeTotal)")
    round3Expect(!view.contains("func breakdown("), "no separate one-day view any more")
    round3Expect(view.contains("Text(tip.emptyText)"), "an empty hour's tooltip says not read yet / no usage")
    round3Expect(!view.contains("p.notes"), "owner 2026-10-04: no notes text under the chart")

    // --- 4. B: Retro-styled menus (owner: "they show up still as a very macOS
    // toggle ... have it in the same vibe as the other buttons") -------------
    for title in ["Range", "Show", "Group by", "Machine"] {
        round3Expect(view.contains("ThemedMenuPicker(\"\(title)\""), "\(title) is a themed menu picker")
    }
    round3Expect(!view.contains(".pickerStyle(.menu)"), "no Analytics menu is a bare native picker any more")
    // The picker is the theme kit's now (vendored Sources/TicToolsTheme).
    let picker = round3Source("Sources/TicToolsTheme/Controls.swift")
    round3Expect(picker.contains(".opacity(themed ? 0 : 1)") && picker.contains(".pickerStyle(.menu)")
                 && picker.contains("let themed = retro || long"),
                 "Standard keeps the native menu, unchanged, for every list short enough for one (#203)")
    round3Expect(picker.contains(".disabled(themed)") && picker.contains(".accessibilityHidden(themed)"),
                 "in Retro the hidden native control takes no Tab stop and no VoiceOver focus")
    round3Expect(picker.contains("content.accessibilityRepresentation { native }"),
                 "VoiceOver reads and changes a short Retro list as the native pop-up button")
    round3Expect(picker.contains(".accessibilityAdjustableAction"), "a long list is an adjustable button (#203)")
    // Detached native panels handle menu keys without taking the owner's
    // key window. The kit's real-event tests exercise these mappings.
    let presentation = round3Source("Sources/TicToolsTheme/RetroMenuPresentation.swift")
    for handler in ["case 125: model.move(1)", "case 126: model.move(-1)", "case 36, 76:", "case 53:"] {
        round3Expect(presentation.contains(handler), "the themed menu keeps its keyboard handler: \(handler)")
    }
    round3Expect(presentation.contains("NSEvent.addLocalMonitorForEvents") && presentation.contains("NSEvent.removeMonitor")
                 && presentation.contains("event.window === owner || event.window === panel"),
                 "the detached menu handles only its owner/panel events and removes its watcher")
    // #203: the panel's root view never changes and nothing frames it from layout.
    round3Expect(presentation.contains("NSHostingView(rootView: ThemedMenuPanel(model: model))")
                 && !presentation.contains("host.rootView =") && !presentation.contains("override func layout()")
                 && presentation.contains("LazyVStack"),
                 "the open menu observes one model, has lazy rows and is never re-framed from layout")
    round3Expect(picker.contains("brand.accentColor") && picker.contains("Rectangle().fill(isOpen ? accent.opacity(0.14) : CRTPalette.panel)"),
                 "square pixel button in the Retro palette")
}

/// The web test's round-3 fixture, verbatim in shape.
private func webHourlyFixture(withHours: Bool = true, recordedSince: String? = nil) -> DesktopUsageAnalytics {
    let metrics = ["tokens", "input", "cacheRead", "cacheWrite", "output", "calls",
                   "estimatedAPIMicros", "subscriptionEquivalentMicros", "actualAPIMicros", "reportedUnknownMicros",
                   "facts", "apiPriceMicros", "payPerUseMicros", "payPerUseEstimatedMicros"]
    func vec(_ tokens: Int64) -> [Int64] { [tokens, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0] }
    var document: [String: Any] = [
        "schemaVersion": 1, "generator": "visualizer.usage-history", "metrics": metrics,
        "accountingZone": "America/New_York", "generatedAt": "2026-09-22T21:30:00Z",
        "firstDay": "2026-09-20", "lastDay": "2026-09-22",
        "dimensions": [
            "provider": ["series": [["key": "anthropic", "label": "Anthropic", "slot": 0],
                                    ["key": "deepseek", "label": "DeepSeek", "slot": 1]]],
            "tool": ["series": [["key": "claudeCode", "label": "Claude Code", "slot": 0],
                                ["key": "opencode", "label": "OpenCode", "slot": 1]]],
        ],
        "days": [
            ["day": "2026-09-21", "total": vec(40), "provider": [[0] + vec(40)], "tool": [[0] + vec(40)]],
            ["day": "2026-09-22", "total": vec(500), "provider": [[0] + vec(300), [1] + vec(200)],
             "tool": [[0] + vec(300), [1] + vec(200)]],
        ],
        "weeks": [],
    ]
    if withHours {
        document["hours"] = [
            "days": ["2026-09-21", "2026-09-22"],
            "tools": [["key": "opencode", "label": "OpenCode"]],
            "entries": [
                ["hour": "2026-09-22T09", "total": vec(120), "provider": [[1] + vec(120)], "tool": [[1] + vec(120)]],
                ["hour": "2026-09-22T14", "total": vec(80), "provider": [[1] + vec(80)], "tool": [[1] + vec(80)]],
            ],
        ]
    }
    if let recordedSince, var hours = document["hours"] as? [String: Any] {
        hours["recordedSince"] = recordedSince
        document["hours"] = hours
    }
    return try! DesktopUsageAnalytics(data: JSONSerialization.data(withJSONObject: document))
}
