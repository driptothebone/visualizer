import Foundation
import ClaudeVisualizerCore

// s127 — owner feedback on the WEB dashboard:
//  1. Usage history range presets (Today … All time) and a one-day breakdown;
//  2. "API spend" read nothing: pay-per-use routes (DeepSeek, Nous Portal) carry
//     Hermes' ESTIMATE, never an actual, so an actual-only metric was empty.
//     The history + `/v1/usage/series` now carry a pay-per-use column: money on
//     `meteredAPI` facts only, each fact's actual amount else its estimate,
//     with the estimated share stated;
//  3. session rows sort the way the app sorts them (a working Hermes profile
//     sat at the bottom of its lane).
// Registered from main.swift by `runS127WebFeedbackTests()`.

private func webExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func webSource(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private enum WebFeedback {
    static let sources = ["s127w-claude", "s127w-hermes"]
    /// Thursday 2026-09-24 12:00 accounting time.
    static let now = Date(timeIntervalSince1970: 1_790_265_600)

    static func micro(_ value: Int64) -> MicroUSD {
        guard let money = try? MicroUSD(value) else { fputs("FAIL: bad micro-USD\n", stderr); exit(1) }
        return money
    }

    static func noonMs(_ day: String) -> Int64 {
        Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 12 * 3_600_000
    }

    static func fact(
        _ event: String, day: String, source: String = "s127w-hermes", harness: UsageHarness = .hermes,
        provider: String, model: String, billing: BillingClass, tokens: Int64, money: [UsageLedgerMoneyAmount]
    ) -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: "inst-web", measurementSource: source, sourceEventID: event, sourceRevision: 1,
            harness: harness, provider: provider, model: model, billingClass: billing, quality: .exactSourceRecorded,
            periodGrain: .day, dayKey: day,
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2,
                                      apiCallCount: 1),
            money: money, sourceAtMs: noonMs(day), observedAtMs: noonMs(day)
        )
    }

    /// One day of every billing class, shaped like the owner's real ledger:
    /// Hermes' metered routes carry an estimate only, a subscription carries its
    /// API-price equivalent, a local model carries an equivalent too (it is
    /// never API spend), and one metered fact carries BOTH an actual and an
    /// estimate (the actual wins, once).
    static func seeded(_ root: URL) -> UsageLedgerStore {
        let path = root.appendingPathComponent("usage-ledger.db").path
        do {
            let writer = try UsageLedgerStore(path: path)
            try writer.registerInstallation(installationID: "inst-web", machineID: "mac-s127weblocal", createdAtMs: 1_770_000_000_000)
            let facts = [
                fact("deepseek", day: "2026-09-23", provider: "deepseek", model: "deepseek-v4.1-flash", billing: .meteredAPI,
                     tokens: 1_000, money: [UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: micro(400_000))]),
                fact("nous", day: "2026-09-23", provider: "nous-portal", model: "glm-5.3-flash", billing: .meteredAPI,
                     tokens: 2_000, money: [UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: micro(100_000))]),
                fact("billed", day: "2026-09-24", provider: "openrouter", model: "deepseek-v4.1-flash", billing: .meteredAPI,
                     tokens: 500, money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: micro(70_000)),
                                          UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: micro(90_000))]),
                fact("sub", day: "2026-09-23", source: "s127w-claude", harness: .claudeCode, provider: "anthropic",
                     model: "claude-opus-5-5", billing: .subscriptionIncluded, tokens: 50_000,
                     money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: micro(9_000_000))]),
                fact("local", day: "2026-09-23", provider: "lab-node", model: "qwen-local", billing: .localSelfHosted,
                     tokens: 3_000, money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: micro(30_000))]),
            ]
            _ = try writer.apply(facts: facts, cursor: nil)
            writer.close()
            return try UsageLedgerStore.openReadOnly(path: path)
        } catch {
            fputs("FAIL: s127 web ledger seed failed: \(error)\n", stderr)
            exit(1)
        }
    }

    static func ask(_ store: UsageLedgerStore, _ target: String) -> (status: Int, document: [String: Any]) {
        let service = ReadOnlyQueryService(sources: ReadOnlyQueryService.Sources(ledger: store, seriesMeasurementSources: sources))
        let caller = ReadOnlyQueryCaller(clientKey: "s127w", isLoopback: true, scopes: ReadOnlyScope.loopbackGrant())
        guard let split = try? ReadOnlyQueryRequestParser.split(target: target),
              let request = try? ReadOnlyQueryRequestParser.local(path: split.path, parameters: split.parameters) else {
            return (0, [:])
        }
        let response = service.handle(request, caller: caller, now: now)
        return (response.status, ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]) ?? [:])
    }
}

func runS127WebFeedbackTests() {
    testS127HistoryCarriesPayPerUseSpendForEstimateOnlyMeteredRoutes()
    testS127UsageSeriesPointsCarryPayPerUseAdditively()
    testS127DesktopPayPerUseLineUsesTheMeteredClassRule()
    testS127WebPageRangesPayPerUseAndRowOrderAreWired()
}

// 1 — the history document's pay-per-use column.
private func testS127HistoryCarriesPayPerUseSpendForEstimateOnlyMeteredRoutes() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("visualizer-s127web-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WebFeedback.seeded(root)
    defer { store.close() }
    guard let built = try? UsageHistoryDocument.build(store: store, measurementSources: WebFeedback.sources,
                                                      localMachineID: "mac-s127weblocal", now: WebFeedback.now) else {
        webExpect(false, "the history document builds"); return
    }
    let doc = built.document
    let metrics = doc["metrics"] as? [String] ?? []
    webExpect(Array(metrics.prefix(12)) == ["tokens", "input", "cacheRead", "cacheWrite", "output", "calls",
                                            "estimatedAPIMicros", "subscriptionEquivalentMicros", "actualAPIMicros",
                                            "reportedUnknownMicros", "facts", "apiPriceMicros"],
              "the existing metric columns keep their positions (the new ones are appended)")
    guard let ppu = metrics.firstIndex(of: "payPerUseMicros"),
          let ppuEst = metrics.firstIndex(of: "payPerUseEstimatedMicros"),
          let actual = metrics.firstIndex(of: "actualAPIMicros") else {
        webExpect(false, "the document names the pay-per-use columns"); return
    }
    let days = doc["days"] as? [[String: Any]] ?? []
    func total(_ day: String) -> [Int64] { (days.first { $0["day"] as? String == day }?["total"] as? [Int64]) ?? [] }
    let wednesday = total("2026-09-23"), thursday = total("2026-09-24")
    webExpect(wednesday.count == metrics.count && thursday.count == metrics.count, "both days carry a full vector")

    // The owner's bug: no metered fact had an actual, so actual-only read zero.
    webExpect(wednesday[actual] == 0, "the estimate-only day has no actual API spend")
    webExpect(wednesday[ppu] == 500_000,
              "pay-per-use = DeepSeek 0.40 + Nous Portal 0.10 estimates; the subscription 9.00 and local 0.03 equivalents are not in it (got \(wednesday[ppu]))")
    webExpect(wednesday[ppuEst] == 500_000, "and all of it is stated as estimated")
    webExpect(thursday[ppu] == 70_000, "a metered fact with an actual counts its actual once, never actual + estimate")
    webExpect(thursday[ppuEst] == 0, "an actual is never labelled estimated")

    // Parts sum to the total in every dimension, and grouping by billing puts
    // all of it under Metered API — local is never API spend.
    let dimensions = doc["dimensions"] as? [String: Any] ?? [:]
    let billingSeries = ((dimensions["billing"] as? [String: Any])?["series"] as? [[String: Any]] ?? [])
        .compactMap { $0["key"] as? String }
    for entry in days {
        let entryTotal = (entry["total"] as? [Int64])?[ppu] ?? -1
        for dimension in UsageHistoryDimension.allCases {
            let rows = entry[dimension.rawValue] as? [[Int64]] ?? []
            webExpect(rows.reduce(Int64(0)) { $0 + $1[ppu + 1] } == entryTotal,
                      "\(dimension.rawValue) pay-per-use parts sum to the entry total")
        }
        for row in entry["billing"] as? [[Int64]] ?? [] where row[ppu + 1] > 0 {
            let key = Int(row[0]) < billingSeries.count ? billingSeries[Int(row[0])] : "?"
            webExpect(key == "meteredAPI", "only the Metered API series carries pay-per-use spend (found \(key))")
        }
    }
    webExpect(ReadOnlyQueryPrivacy.scan(doc).isEmpty, "the new columns pass the privacy scan")
}

// 2 — `/v1/usage/series`, additively.
private func testS127UsageSeriesPointsCarryPayPerUseAdditively() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("visualizer-s127web-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WebFeedback.seeded(root)
    defer { store.close() }

    let daily = WebFeedback.ask(store, "/v1/usage/series?grain=day&from=2026-09-23&to=2026-09-24&group=provider")
    webExpect(daily.status == 200, "the daily series answers (\(daily.status))")
    let totals = daily.document["totals"] as? [[String: Any]] ?? []
    let wednesday = totals.first { $0["period"] as? String == "2026-09-23" } ?? [:]
    webExpect(wednesday["payPerUseMicros"] as? Int64 == 500_000 && wednesday["payPerUseEstimatedMicros"] as? Int64 == 500_000,
              "a point carries the pay-per-use spend and its estimated share")
    webExpect((wednesday["payPerUseUSD"] as? Double).map { abs($0 - 0.5) < 1e-9 } == true, "and the dollar figure")
    webExpect(wednesday["apiPriceTotalMicros"] as? Int64 == 9_530_000, "the API-price total is unchanged (0.4 + 0.1 + 9 + 0.03)")
    let money = wednesday["moneyMicrosByKind"] as? [String: Any] ?? [:]
    webExpect(money["actualAPI"] as? Int64 == 0 && money["estimatedAPI"] as? Int64 == 500_000,
              "the money kinds stay as they were — additive, nothing renamed")
    let series = daily.document["series"] as? [[String: Any]] ?? []
    let deepseek = series.first { $0["key"] as? String == "deepseek" }?["points"] as? [[String: Any]] ?? []
    webExpect(deepseek.first?["payPerUseMicros"] as? Int64 == 400_000, "series points carry it per provider")

    // The API billing filter is pay-per-use only: its facts show, and local
    // inference answers no pay-per-use spend at all.
    let metered = WebFeedback.ask(store, "/v1/usage/series?grain=day&from=2026-09-23&to=2026-09-24&billing=meteredAPI")
    let meteredTotals = metered.document["totals"] as? [[String: Any]] ?? []
    webExpect(meteredTotals.count == 2 && meteredTotals.reduce(Int64(0)) { $0 + (($1["payPerUseMicros"] as? Int64) ?? 0) } == 570_000,
              "a meteredAPI filter shows the metered facts and their spend")
    let local = WebFeedback.ask(store, "/v1/usage/series?grain=day&from=2026-09-23&to=2026-09-24&billing=localSelfHosted")
    let localTotals = local.document["totals"] as? [[String: Any]] ?? []
    webExpect(localTotals.count == 1 && localTotals.first?["payPerUseMicros"] as? Int64 == 0,
              "local usage is never pay-per-use API spend")
}

// 3 — desktop Usage reports agrees with history on each day.
private func testS127DesktopPayPerUseLineUsesTheMeteredClassRule() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("visualizer-s127spend-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    WebFeedback.seeded(root).close()
    let reader = UsageReportDetailSource(ledgerPath: root.appendingPathComponent("usage-ledger.db").path,
                                         measurementSources: WebFeedback.sources)
    func spend(_ day: String) throws -> UsageReportDashboard.Spend? {
        let details = try reader.read(period: .day(day), scope: .api, includeBreakdowns: false,
                                      projectAssignments: [:], projectGroups: [:])
        return UsageReportDashboard.summary(details: details, scope: .api).payPerUse
    }
    do {
        let estimated = try spend("2026-09-23")
        let billed = try spend("2026-09-24")
        let empty = try spend("2026-09-25")
        webExpect(estimated == UsageReportDashboard.Spend(microUSD: 500_000, isEstimate: true),
                  "estimate-only calls count as estimated spend, excluding subscription and local equivalents")
        webExpect(billed == UsageReportDashboard.Spend(microUSD: 70_000, isEstimate: false),
                  "a recorded charge suppresses the same call's estimate and its estimate label")
        webExpect(empty == nil, "no metered usage, no line")
    } catch {
        webExpect(false, "desktop spend read failed: \(error)")
    }
    webExpect(UsageBillingScope.api.includedBillingClasses == [.meteredAPI], "the API scope is pay-per-use only; local is not API")
}

// 4 — the page: presets, the pay-per-use metric, row order; the docs.
private func testS127WebPageRangesPayPerUseAndRowOrderAreWired() {
    let page = webSource("dashboard/index.html")
    webExpect(page.contains(#"const HISTORY_RANGE_ORDER = ["today", "yesterday", "7d", "30d", "90d", "month", "lastMonth", "3months", "all"];"#),
              "the history offers calendar presets")
    webExpect(page.contains(#"const HISTORY_DEFAULT_RANGE = "7d";"#), "and opens on a short window")
    webExpect(!page.contains("const HISTORY_RANGES = {"), "the old 30d/90d/All table is gone")
    // Round 3 (owner): a one-day range keeps the same chart, hour by hour —
    // never a one-bar chart, and no longer a separate breakdown view.
    webExpect(page.contains("historyHourly(doc, rangeWindow.start, built.buckets[0]") && !page.contains("breakdownHTML("),
              "a one-day range renders the same chart hour by hour, not a one-bar chart")
    webExpect(page.contains(#"label: "API spend (pay-per-use)", fields: ["payPerUseMicros"]"#),
              "the spend metric reads the pay-per-use column")
    webExpect(!page.contains("API spend (actual only)"), "no metric claims to be actual-only")
    webExpect(page.contains("return hermesProfileGroups(candidates).flatMap") && page.contains("compareProfileNames(a.label,b.label)"),
              "every lane uses the shared stable state/name profile order")
    let docs = webSource("docs/CLI.md")
    webExpect(docs.contains("payPerUseMicros") && docs.contains("payPerUseEstimatedMicros"),
              "the series contract documents the pay-per-use fields (docs/CLI.md; the HTTP API's document is retired)")
}
