import Foundation
import ClaudeVisualizerCore

// Round 2 (owner, 2026-10-01) — the desktop Analytics row is the web
// dashboard's Usage history chart, native: "if i go my cursor on each of those
// rows how we have inside of the web thing nothing shows up ... it seems like a
// simplified version". `DesktopUsageAnalytics` ports the web page's
// history-contract block, so these checks replay `dashboard/test_usage_history.mjs`
// over the SAME fixture and expect the SAME answers — then pin the desktop's
// own pieces (presentation, tooltip, machine slices, the row's placement).

private func analyticsExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: desktop analytics \(message)\n", stderr); exit(1) }
}

/// The node test's fixture, verbatim in shape: a document like UsageHistoryDocument.
private func webFixture(dropping drop: Int = 0, approximate: Bool = false, zone: String? = nil) -> DesktopUsageAnalytics {
    let metrics = ["tokens", "input", "cacheRead", "cacheWrite", "output", "calls",
                   "estimatedAPIMicros", "subscriptionEquivalentMicros", "actualAPIMicros", "reportedUnknownMicros",
                   "facts", "apiPriceMicros", "payPerUseMicros", "payPerUseEstimatedMicros"]
    func vec(_ tokens: Int64, est: Int64 = 0, sub: Int64 = 0, actual: Int64 = 0, reported: Int64 = 0,
             calls: Int64 = 0, price: Int64? = nil, ppu: Int64 = 0, ppuEst: Int64 = 0) -> [Int64] {
        let best = actual != 0 ? actual : (est != 0 ? est : sub)
        return [tokens, 0, 0, 0, 0, calls, est, sub, actual, reported, 1, price ?? best, ppu, ppuEst]
    }
    var week: [String: Any] = ["week": "2026-W36", "weekOnly": true, "start": "2026-08-31",
                               "total": vec(7000, sub: 9_000_000),
                               "provider": [[0] + vec(7000, sub: 9_000_000)], "tool": [[0] + vec(7000)]]
    if approximate { week["approximate"] = ["provider": [0]] }
    var document: [String: Any] = [
        "schemaVersion": 1, "generator": "visualizer.usage-history",
        "metrics": Array(metrics.prefix(metrics.count - drop)),
        "firstDay": "2026-09-14", "lastDay": "2026-09-24",
        "dimensions": [
            "provider": ["series": [
                ["key": "anthropic", "label": "Anthropic", "slot": 0],
                ["key": "openai", "label": "OpenAI", "slot": 4],
                ["key": "other", "label": "Other", "slot": -1],
            ]],
            "tool": ["series": [["key": "claudeCode", "label": "Claude Code", "slot": 0],
                                ["key": "codexCLI", "label": "Codex CLI", "slot": 4]]],
        ],
        "days": [
            ["day": "2026-09-14", "total": vec(100, sub: 2_000_000),
             "provider": [[0] + vec(100, sub: 2_000_000)], "tool": [[0] + vec(100)]],
            ["day": "2026-09-22",
             "total": vec(300, est: 1_500_000, actual: 250_000, price: 1_250_000, ppu: 1_250_000, ppuEst: 1_000_000),
             "provider": [[0] + vec(200, est: 1_000_000, ppu: 1_000_000, ppuEst: 1_000_000),
                          [1] + vec(90, est: 500_000, actual: 250_000, price: 250_000, ppu: 250_000), [2] + vec(10)],
             "tool": [[0] + vec(200), [1] + vec(100)]],
            ["day": "2026-09-24", "total": vec(50, reported: 3_000_000),
             "provider": [[1] + vec(50, reported: 3_000_000)], "tool": [[1] + vec(50)]],
        ],
        "weeks": [week],
        "coverage": ["state": "partial", "reasons": ["some_weeks_exist_only_as_weekly_totals",
                                                     "calls_not_recorded_by_every_source", "made_up_reason"]],
    ]
    if let zone { document["accountingZone"] = zone }
    return try! DesktopUsageAnalytics(data: JSONSerialization.data(withJSONObject: document))
}

private func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
}

func runDesktopUsageAnalyticsTests() {
    typealias A = DesktopUsageAnalytics
    let doc = webFixture()

    // --- The web's controls, labels and defaults --------------------------------
    analyticsExpect(A.Range.allCases.map(\.label)
        == ["Today", "Yesterday", "7 days", "30 days", "90 days", "This month", "Last month", "Last 3 months", "All time"],
        "range presets are the web's, in the web's order")
    analyticsExpect(A.Range.allCases.map(\.rawValue) == ["today", "yesterday", "7d", "30d", "90d", "month", "lastMonth", "3months", "all"],
        "range keys match the web's")
    analyticsExpect(doc.window(.ninetyDays, today: "2026-10-04").start == "2026-07-07" && doc.window(.ninetyDays, today: "2026-10-04").end == "2026-10-04", "90 days is rolling")
    analyticsExpect(doc.window(.threeMonths, today: "2026-10-04").start == "2026-08-01" && doc.window(.threeMonths, today: "2026-10-04").end == "2026-10-04", "last 3 months is calendar")
    analyticsExpect(doc.window(.threeMonths, today: "2026-02-10").start == "2025-12-01" && doc.window(.threeMonths, today: "2026-02-10").end == "2026-02-10", "across a year")
    analyticsExpect(A.defaultRange == .sevenDays && A.defaultMetric == .total && A.defaultDimension == .provider,
        "defaults match the web (7 days, total at API prices, provider)")
    analyticsExpect(A.Metric.allCases.map(\.label)
        == ["Total at API prices", "Tokens", "API spend (pay-per-use)", "Reported cost", "Calls"],
        "every web metric is offered")
    analyticsExpect(A.Dimension.allCases.map(\.label) == ["Provider", "Tool", "Model", "Billing", "Machine"],
        "every web grouping is offered")
    analyticsExpect(A.Grain.allCases.map(\.label) == ["Day", "Week", "Month"], "day/week/month grains")
    var selection = A.Selection(range: .all, grain: .month, dimension: .tool, hidden: ["claudeCode"])
    selection.choose(range: .thirtyDays)
    analyticsExpect(selection.grain == nil, "choosing a range returns the grain to automatic (web)")
    selection.choose(dimension: .provider)
    analyticsExpect(selection.hidden.isEmpty, "choosing a grouping shows every series again (web)")

    // --- Metrics by name, money in dollars, one figure per fact -----------------
    let day22 = doc.buckets(range: .today, grain: .day, today: "2026-09-22").buckets[0]
    let day22Stack = doc.stacks([day22], dimension: .provider, metric: .spend, hidden: [])[0]
    analyticsExpect(day22Stack.total == 1.25 && day22Stack.estimated == 1, "pay-per-use spend 1.25, estimated share 1")
    analyticsExpect(doc.stacks([day22], dimension: .provider, metric: .total, hidden: [])[0].total == 1.25,
        "a fact with actual + estimate counts once at API prices")
    analyticsExpect(doc.stacks([day22], dimension: .provider, metric: .tokens, hidden: [])[0].total == 300,
        "tokens read by name")
    analyticsExpect(doc.metricAvailable(.spend) && !webFixture(dropping: 2).metricAvailable(.spend),
        "an older history file without the pay-per-use column is recognised, not read as zero")
    let breakdown = A.breakdown(day22Stack)
    analyticsExpect(breakdown.map(\.key) == ["anthropic", "openai"] && breakdown.map(\.share) == [0.8, 0.2]
                    && breakdown.map(\.estimated) == [1, 0], "a one-day breakdown is largest first with shares")

    // --- Ranges (counted from TODAY's accounting day) ----------------------------
    func w(_ range: A.Range, _ today: String) -> [String?] {
        let window = doc.window(range, today: today)
        return [window.start, window.end]
    }
    analyticsExpect(w(.all, "") == ["2026-08-31", "2026-09-24"], "All starts at the earliest week-only week")
    analyticsExpect(w(.today, "") == ["2026-09-24", "2026-09-24"], "no today → the document's last day")
    analyticsExpect(w(.yesterday, "2026-09-24") == ["2026-09-23", "2026-09-23"], "yesterday")
    analyticsExpect(w(.sevenDays, "2026-09-24") == ["2026-09-18", "2026-09-24"], "7 days")
    analyticsExpect(w(.thirtyDays, "2026-09-24") == ["2026-08-26", "2026-09-24"], "30 days")
    analyticsExpect(w(.month, "2026-09-24") == ["2026-09-01", "2026-09-24"], "this month")
    analyticsExpect(w(.lastMonth, "2026-03-10") == ["2026-02-01", "2026-02-28"], "last month")
    analyticsExpect(w(.lastMonth, "2027-01-05") == ["2026-12-01", "2026-12-31"], "last month across a year")
    analyticsExpect(w(.yesterday, "2026-03-01") == ["2026-02-28", "2026-02-28"], "yesterday across February")
    analyticsExpect(w(.all, "2026-09-26") == ["2026-08-31", "2026-09-26"], "All time runs to today")
    analyticsExpect(webFixture(zone: "America/New_York").today(now: utc(2026, 9, 25, 4, 30)) == "2026-09-25",
        "today is the accounting zone's day, never the viewer's")
    analyticsExpect(webFixture(zone: "Not/AZone").today(now: utc(2026, 9, 24, 20)) == "2026-09-24",
        "an unknown zone falls back to the document's last day")

    // --- Buckets: every day a column; week-only totals never spread over days ---
    let daily = doc.buckets(range: .all, grain: .day, today: "")
    analyticsExpect(daily.buckets.count == 25 && daily.excludedWeeks == 1, "25 day columns, the weekly total excluded")
    analyticsExpect(doc.stacks(daily.buckets, dimension: .provider, metric: .tokens, hidden: [])
        .reduce(0) { $0 + $1.total } == 450, "day columns sum to the day facts")
    let weekly = doc.buckets(range: .all, grain: .week, today: "")
    analyticsExpect(weekly.buckets.map(\.key) == ["2026-W36", "2026-W37", "2026-W38", "2026-W39"] && weekly.buckets[0].weekOnly,
        "ISO weeks, the week-only one flagged")
    let monthly = doc.buckets(range: .all, grain: .month, today: "")
    let monthStacks = doc.stacks(monthly.buckets, dimension: .provider, metric: .tokens, hidden: [])
    analyticsExpect(monthly.buckets.map(\.key) == ["2026-08", "2026-09"] && monthStacks[1].total == 7450,
        "W36 (Thursday Sep 3) folds into September")
    analyticsExpect(A.weekKey("2026-12-31") == "2026-W53" && A.weekKey("2027-01-04") == "2027-W01"
                    && A.weekStart("2026-W01") == "2025-12-29" && A.weekMonth("2026-W27") == "2026-07",
        "ISO week calendar math matches the web")

    // --- Series: colour by slot, hiding never repaints, approximate weeks -------
    let stacks = doc.stacks(weekly.buckets, dimension: .provider, metric: .tokens, hidden: [])
    let hidden = doc.stacks(weekly.buckets, dimension: .provider, metric: .tokens, hidden: ["anthropic"])
    analyticsExpect(doc.series(for: .provider).map(\.slot) == [0, 4, -1], "slots by entity; Other is neutral")
    analyticsExpect(stacks[3].total == 350 && hidden[3].total == 150, "a hidden series leaves the stack and its total")
    analyticsExpect(hidden[3].segments.first { $0.key == "openai" }?.slot == 4, "hiding never repaints the survivors")
    analyticsExpect(stacks[0].segments.allSatisfy { $0.weekOnly && !$0.approximate }, "week-only parts are their own segments")
    let rough = webFixture(approximate: true)
    let roughStacks = rough.stacks(rough.buckets(range: .all, grain: .week, today: "").buckets,
                                   dimension: .provider, metric: .tokens, hidden: [])
    analyticsExpect(roughStacks[0].segments.allSatisfy(\.approximate) && roughStacks[3].segments.allSatisfy { !$0.approximate },
        "Core-flagged weekly parts are approximate; day parts never are")

    // --- Axis and the web's number formatting, character for character ---------
    analyticsExpect(A.niceScale(350) == A.Scale(max: 400, ticks: [0, 100, 200, 300, 400]), "nice axis")
    analyticsExpect(A.niceScale(0).ticks == [0, 0.25, 0.5, 0.75, 1], "an empty view still draws an axis")
    analyticsExpect(A.format(.tokens, 1_250_000) == "1.3M", "tokens 1.3M")
    analyticsExpect(A.format(.total, 12.5) == "$12.50", "money $12.50")
    analyticsExpect(A.format(.spend, 1500) == "$1.5K", "money $1.5K")
    analyticsExpect(A.format(.spend, 0.004) == "<$0.01", "sub-cent never reads $0.00")
    analyticsExpect(A.format(.spend, 0) == "$0.00", "zero money")
    analyticsExpect(A.format(.total, 0.125) == "$0.13" && A.format(.total, 250.5) == "$251",
        "ties round up like JS toFixed / Math.round, not to even")
    analyticsExpect(A.format(.tokens, 123_456) == "123K" && A.format(.tokens, 12_345) == "12.3K"
                    && A.format(.calls, 7) == "7", "token and call formats")
    analyticsExpect(A.autoGrain(dayCount: 30) == .day && A.autoGrain(dayCount: 200) == .week
                    && A.autoGrain(dayCount: 1000) == .month, "automatic grain")
    analyticsExpect(doc.coverageText.count == 2, "known coverage reasons explained; unknown tokens not echoed")

    // --- The presentation the row draws, and the hover tooltip -------------------
    let now = utc(2026, 9, 24)
    let week = doc.present(A.Selection(), now: now)  // 7 days ending Sep 24 (New York)
    analyticsExpect(week.grain == .day && week.stacks.count == 7 && !week.isSingleDay, "7 days → 7 day columns")
    analyticsExpect(week.headline == "$1.25" && week.headlineDetail == "total at API prices · Sep 18 → Sep 24",
        "headline matches the web summary line: \(week.headline) \(week.headlineDetail)")
    analyticsExpect(week.activity == "1 of 7 days with usage", "activity line")
    analyticsExpect(week.historySpan == "2026-08-31 → 2026-09-24 · 25 days of history", "history span line")
    analyticsExpect(week.compactSummary == "7 days · $1.25", "the collapsed row's summary")
    analyticsExpect(week.notes.first?.hasPrefix("Total at API prices: every fact at API prices") == true,
        "the metric note leads the notes")
    let tipIndex = week.stacks.firstIndex { $0.bucket.key == "2026-09-22" }!
    let tip = A.tooltip(week.stacks[tipIndex], metric: .tokens)
    analyticsExpect(tip.title == "Sep 22", "the tooltip names the bucket")
    let tokens = doc.present(A.Selection(metric: .tokens), now: now)
    let tokenTip = A.tooltip(tokens.stacks[tipIndex], metric: .tokens)
    analyticsExpect(tokenTip.rows.map(\.label) == ["Other", "OpenAI", "Anthropic"]
                    && tokenTip.rows.map(\.value) == ["10", "90", "200"] && tokenTip.total == "300"
                    && tokenTip.totalLabel == "Total",
        "the tooltip lists top layer first with the web's numbers and a total")
    let spend = doc.present(A.Selection(metric: .spend), now: now)
    let spendTip = A.tooltip(spend.stacks[tipIndex], metric: .spend)
    analyticsExpect(spendTip.rows.map(\.label) == ["OpenAI", "Anthropic · est."] && spendTip.totalLabel == "Total (est.)"
                    && spendTip.total == "$1.25", "estimated parts are marked like the web")
    let monthView = doc.present(A.Selection(range: .all, grain: .week), now: now)
    let weekTip = A.tooltip(monthView.stacks[0], metric: .total)
    analyticsExpect(weekTip.title == "Week of Aug 31" && weekTip.rows.first?.label == "Anthropic · weekly total"
                    && weekTip.total == "$9.00", "a week-only total is named in the tooltip")
    analyticsExpect(A.tableLabel(monthView.stacks[0]) == "Week of Aug 31 *", "table marks weekly totals")
    // Round 3: a one-day range keeps the chart, hour by hour; this file
    // predates hourly detail, so it says so and keeps the whole day.
    let today = doc.present(A.Selection(range: .today), now: utc(2026, 9, 22))
    analyticsExpect(today.isSingleDay && today.activity == nil && today.stacks.isEmpty
                    && today.hourly?.chartUnavailable?.hasPrefix("Hourly detail is unavailable") == true
                    && today.hourly?.unplaced.segments.map(\.key) == ["anthropic", "openai"] && today.headline == "$1.25",
        "a one-day range is never a one-bar chart nor a separate view")

    // Desktop-only truncation keeps the web tooltip and raw stack unchanged.
    // Exercise both grains, every metric, ties, hidden series and weekly marks.
    let manySeries = (0..<18).map { i in
        ["key": "model-\(i)", "label": "Model \(i)", "slot": i % 7] as [String: Any]
    }
    let values = (0..<18).map { i -> [Int] in
        let value = (i / 2 + 1) * 1000  // ties deliberately preserve web row order
        return [i, value, value, value, value, value, value]
    }
    let fixture: [String: Any] = [
        "metrics": ["tokens", "calls", "apiPriceMicros", "payPerUseMicros", "payPerUseEstimatedMicros", "reportedUnknownMicros"],
        "dimensions": ["model": ["series": manySeries]], "days": [],
        "weeks": [["week": "2026-W36", "model": values, "approximate": ["model": [17]]]],
        "firstDay": "2026-08-31", "lastDay": "2026-09-06"
    ]
    let many = try! A(data: JSONSerialization.data(withJSONObject: fixture))
    for grain in [A.Grain.week, .month] {
        for metric in A.Metric.allCases {
            for count in [0, 1, 6, 7, 18] {
                let hidden = Set((count..<18).map { "model-\($0)" })
                let buckets = many.buckets(range: .all, grain: grain, today: "2026-09-06").buckets
                let stack = many.stacks(buckets, dimension: .model, metric: metric, hidden: hidden)
                    .first { !$0.segments.isEmpty } ?? many.stacks(buckets, dimension: .model, metric: metric, hidden: hidden).last!
                let full = A.tooltip(stack, metric: metric)
                let bounded = A.desktopTooltipRows(stack, metric: metric)
                analyticsExpect(full.rows.count == count && bounded.rows.count == min(count, 6),
                    "desktop cap is six, web still retains every row (\(grain), \(metric), \(count))")
                let ranked = Array(zip(full.rows, stack.segments.reversed())).sorted {
                    $0.1.value == $1.1.value ? $0.0.id < $1.0.id : $0.1.value > $1.1.value
                }
                let expected = count > 6 ? Array(ranked.prefix(6).map { $0.0 }) : full.rows
                analyticsExpect(bounded.rows.map(\.id) == expected.map(\.id)
                    && bounded.rows.map(\.label) == expected.map(\.label)
                    && bounded.rows.map(\.value) == expected.map(\.value)
                    && bounded.rows.map(\.slot) == expected.map(\.slot),
                    "top raw values, stable ties, exact web strings/weekly estimates/colors; small lists retain stack order")
                let remainder = ranked.dropFirst(6).reduce(0) { $0 + $1.1.value }
                analyticsExpect(bounded.remainder == (count > 6 ? "+\(count - 6) more · \(A.format(metric, remainder))" : nil),
                    "remainder sums unrounded values in the selected metric, not formatted row strings")
                analyticsExpect(A.tooltip(stack, metric: metric).total == full.total
                    && A.tooltip(stack, metric: metric).totalLabel == full.totalLabel
                    && A.tooltip(stack, metric: metric).rows.count == count,
                    "presentation truncation cannot change full tooltip/total or source stack")
            }
        }
    }

    // --- Machines: one Mac shows only its own numbers ---------------------------
    let machineDoc: [String: Any] = [
        "lastDay": "2026-09-25", "metrics": ["tokens", "facts"],
        "dimensions": ["machine": ["series": [["key": "m-peer", "label": "Example Mac"],
                                              ["key": "m-local", "label": "This Mac"],
                                              ["key": "other", "label": "Other"]]],
                       "provider": ["series": [["key": "anthropic", "label": "Anthropic", "slot": 0]]]],
        "days": [["day": "2026-09-24", "total": [1, 1], "provider": [[0, 1, 1]]],
                 ["day": "2026-09-25", "total": [2, 1], "provider": [[0, 2, 1]]]],
        "weeks": [["week": "2026-W30", "total": [3, 1], "provider": [[0, 3, 1]]]],
        "machines": [
            "m-local": ["days": [["day": "2026-09-25", "total": [2, 1], "provider": [[0, 2, 1]]]], "weeks": []],
            "m-peer": ["days": [["day": "2026-09-24", "total": [1, 1], "provider": [[0, 1, 1]]]],
                       "weeks": [["week": "2026-W30", "total": [3, 1], "provider": [[0, 3, 1]]]]],
        ],
    ]
    let machines = try! A(data: JSONSerialization.data(withJSONObject: machineDoc))
    analyticsExpect(machines.machineOptions.map(\.label) == ["All machines", "Example Mac", "This Mac"],
        "machine choices: all, then each named Mac (Other is a fold, not a Mac)")
    let peer = machines.present(A.Selection(range: .all, grain: .day, metric: .tokens, machine: "m-peer"), now: utc(2026, 9, 25))
    let local = machines.present(A.Selection(range: .all, grain: .day, metric: .tokens, machine: "m-local"), now: utc(2026, 9, 25))
    analyticsExpect(peer.rangeTotal == 1 && local.rangeTotal == 2 && peer.scopeLabel == "Example Mac",
        "one Mac shows only its own days")
    var old = machineDoc
    old["machines"] = nil
    let oldDoc = try! A(data: JSONSerialization.data(withJSONObject: old))
    let oldPeer = oldDoc.present(A.Selection(range: .all, metric: .tokens, machine: "m-peer"), now: utc(2026, 9, 25))
    analyticsExpect(oldPeer.rangeTotal == 0 && oldPeer.unavailableReason != nil,
        "without per-machine data a Mac shows nothing — and says so — never another Mac's numbers")
    let stale = machines.present(A.Selection(range: .all, metric: .tokens, machine: "m-gone"), now: utc(2026, 9, 25))
    analyticsExpect(stale.scopeLabel == "all machines" && stale.rangeTotal == 3, "a Mac that left the document reads as all")

    // --- Missing data is unavailable with a reason, never a silent zero ----------
    var empty = machineDoc
    empty["days"] = []
    empty["weeks"] = []
    empty["machines"] = nil
    let none = try! A(data: JSONSerialization.data(withJSONObject: empty)).present(A.Selection(), now: utc(2026, 9, 25))
    analyticsExpect(none.unavailableReason != nil && none.compactSummary == "no usage recorded",
        "an empty history states why instead of drawing zeros")
    analyticsExpect(webFixture(dropping: 2).present(A.Selection(metric: .spend), now: now).notes.first?
        .contains("predates the column") == true, "a missing metric column is named, not read as zero")
    analyticsExpect((try? A(data: Data("{\"generator\":\"other\",\"days\":[],\"dimensions\":{}}".utf8))) == nil,
        "a foreign document is refused")

    // --- The row: collapsible like every section, collapsed, before Usage reports
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let window = (try? sourceText(contentsOf: root.appendingPathComponent(
        "visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift"), encoding: .utf8)) ?? ""
    analyticsExpect(window.contains("@State private var showAnalyticsSection = false"), "Analytics is collapsed on every open")
    analyticsExpect(window.contains("title: \"Analytics\",\n                isExpanded: $showAnalyticsSection"),
        "Analytics uses the shared section header row (same header/chevron style)")
    // #72: by default — the owner can now move it in Settings › Appearance › Sections.
    let defaultOrder = DashboardSectionOrder.standard.items
    analyticsExpect(defaultOrder.firstIndex(of: .analytics).map { defaultOrder[$0 + 1] } == .usageReports
                    && window.contains("case .analytics: analyticsSection.hudBrackets()"),
        "Analytics sits directly before Usage reports")
    let overview = window.range(of: "DashboardOverviewView(scanner: scanner, activity: activity)")
    let firstAnalytics = window.range(of: "analyticsSection.hudBrackets()")
    analyticsExpect(overview != nil && firstAnalytics != nil && !window.contains("UsageAnalyticsView(isRetro"),
        "Analytics is no longer an always-visible block at the top")

    // #20: provenance help does not change money kinds or either theme's layout.
    analyticsExpect(CostEstimateCopy.help == "Estimated from local session logs; your provider bill is authoritative.",
        "cost copy explicitly identifies the local estimate and the authoritative bill")
    analyticsExpect(doc.present(A.Selection(metric: .total), now: now).notes.contains(CostEstimateCopy.help),
        "analytics preserves provenance in its model as well as the UI")
    for file in ["WeeklySummaryView.swift", "WeeklyDetailView.swift", "DetailSessionRowView.swift",
                 "PeerSessionsView.swift", "DetailWindowView.swift", "UsageReportsView.swift", "UsageAnalyticsView.swift"] {
        let source = try! sourceText(contentsOf: root.appendingPathComponent(
            "visualizer/visualizer/ClaudeVisualizer/Views/" + file), encoding: .utf8)
        analyticsExpect(source.contains("CostEstimateCopy.help"), "local cost surface uses shared provenance help: \(file)")
    }
}
