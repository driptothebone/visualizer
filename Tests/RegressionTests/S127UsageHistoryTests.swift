import Foundation
import ClaudeVisualizerCore

// s127 — usage history: the dashboard's `usage-history.json` document, the
// `/api/usage-history` route, the page's chart section and the read-only API's
// `GET /v1/usage/series`. Registered from main.swift by
// `runS127UsageHistoryTests()`.

private func s127Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private let s127RepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func s127Source(_ relative: String) -> String {
    (try? sourceText(contentsOf: s127RepoRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private enum S127 {
    static let sources = ["s127-claude-probe", "s127-codex-probe", "s127-hermes-probe", "legacy-claude-weekly"]
    static let localMachine = "mac-s127localmachine"
    static let otherMachine = "mac-s127othermachine"
    /// Thursday 2026-09-24 12:00 accounting time.
    static let now = Date(timeIntervalSince1970: 1_790_265_600)

    static func scratch(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("visualizer-s127-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return url
    }

    static func micro(_ value: Int64) -> MicroUSD {
        guard let money = try? MicroUSD(value) else { fputs("FAIL: bad micro-USD\n", stderr); exit(1) }
        return money
    }

    static func noonMs(_ day: String) -> Int64 {
        Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 12 * 3_600_000
    }

    static func dayFact(
        _ event: String, day: String, source: String = "s127-claude-probe", harness: UsageHarness = .claudeCode,
        provider: String = "anthropic", model: String = "claude-opus-5-5", billing: BillingClass = .subscriptionIncluded,
        installation: String = "inst-local", tokens: Int64, calls: Int64? = 3, money: [UsageLedgerMoneyAmount] = [],
        quality: MeasurementQuality = .exactSourceRecorded
    ) -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: installation, measurementSource: source, sourceEventID: event, sourceRevision: 1,
            harness: harness, provider: provider, model: model, billingClass: billing, quality: quality,
            periodGrain: .day, dayKey: day,
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 4, cacheReadTokens: tokens / 2,
                                      outputTokens: tokens - tokens / 4 - tokens / 2, apiCallCount: calls),
            money: money, sourceAtMs: noonMs(day), observedAtMs: noonMs(day)
        )
    }

    static func weekFact(_ event: String, week: String, harness: UsageHarness = .claudeCode, tokens: Int64,
                         money: [UsageLedgerMoneyAmount] = []) -> UsageLedgerFact {
        let monday = AccountingCalendar.dayKey(for: AccountingCalendar.mondayStart(forWeekKey: week)!)
        let ms = noonMs(AccountingCalendar.dayKey(monday, shiftedByDays: 2)!)
        return UsageLedgerFact(
            installationID: "inst-local", measurementSource: "legacy-claude-weekly", sourceEventID: event,
            sourceRevision: 1, harness: harness, provider: "claude", model: "claude-opus-5", billingClass: .subscriptionIncluded,
            quality: .reconstructed, periodGrain: .week, weekKey: week,
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2),
            money: money, sourceAtMs: ms, observedAtMs: ms
        )
    }

    /// A seeded ledger, closed, then reopened READ-ONLY the way both readers see it.
    static func seededLedger(_ root: URL) -> (path: String, store: UsageLedgerStore) {
        let path = root.appendingPathComponent("usage-ledger.db").path
        do {
            let writer = try UsageLedgerStore(path: path)
            try writer.registerInstallation(installationID: "inst-local", machineID: localMachine, createdAtMs: 1_770_000_000_000)
            try writer.registerInstallation(installationID: "inst-other", machineID: otherMachine, createdAtMs: 1_770_000_000_000)
            let facts: [UsageLedgerFact] = [
                // Two Claude Code days in W38, one with API-equivalent money.
                dayFact("c1", day: "2026-09-15", tokens: 1_000,
                        money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: micro(2_000_000))]),
                dayFact("c2", day: "2026-09-16", model: "claude-fable-5", tokens: 3_000),
                // Codex CLI on the other machine, W39.
                dayFact("x1", day: "2026-09-22", source: "s127-codex-probe", harness: .codexCLI, provider: "openai-codex",
                        model: "gpt-5.6-sol", installation: "inst-other", tokens: 5_000, calls: nil,
                        money: [UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: micro(1_500_000))]),
                // Hermes metered spend, W39, and a model id that must never be a
                // label. It carries BOTH an actual and an estimated amount (the
                // ledger allows one row per kind): "Total at API prices" must
                // count the actual once, never both.
                dayFact("h1", day: "2026-09-23", source: "s127-hermes-probe", harness: .hermes, provider: "deepseek",
                        model: "/Users/someone/models/private.gguf", billing: .meteredAPI, tokens: 700,
                        money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: micro(250_000)),
                                UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: micro(900_000)),
                                UsageLedgerMoneyAmount(kind: .sourceReportedUnknown, amount: micro(40_000))],
                        quality: .lowerBound),
                // Week-only legacy totals: W30 has no day facts (kept), W38 does
                // for Claude Code (dropped — it would count that week twice).
                weekFact("w30", week: "2026-W30", tokens: 40_000,
                         money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: micro(9_000_000))]),
                weekFact("w38", week: "2026-W38", tokens: 90_000),
            ]
            _ = try writer.apply(facts: facts, cursor: nil)
            writer.close()
            return (path, try UsageLedgerStore.openReadOnly(path: path))
        } catch {
            fputs("FAIL: s127 ledger seed failed: \(error)\n", stderr)
            exit(1)
        }
    }

    static func service(_ store: UsageLedgerStore?, sources: [String] = S127.sources) -> ReadOnlyQueryService {
        ReadOnlyQueryService(sources: ReadOnlyQueryService.Sources(ledger: store, seriesMeasurementSources: sources))
    }

    static func ask(_ service: ReadOnlyQueryService, _ target: String) -> (status: Int, document: [String: Any], code: String?) {
        let caller = ReadOnlyQueryCaller(clientKey: "s127", isLoopback: true, scopes: ReadOnlyScope.loopbackGrant())
        do {
            let split = try ReadOnlyQueryRequestParser.split(target: target)
            let request = try ReadOnlyQueryRequestParser.local(path: split.path, parameters: split.parameters)
            let response = service.handle(request, caller: caller, now: now)
            let document = ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]) ?? [:]
            return (response.status, document, response.error?.code)
        } catch let error as ReadOnlyQueryError {
            return (error.httpStatus, [:], error.code)
        } catch {
            return (0, [:], "unexpected")
        }
    }
}

func runS127UsageHistoryTests() {
    testS127LabelsNormalizeProvidersAndRefuseUnsafeModelIds()
    testS127SeriesColorsFollowTheEntityAndFoldAnEighthIntoOther()
    testS127HistoryDocumentMatchesTheLedgerAndKeepsGrainsApart()
    testS127HistoryDocumentIsPrivateBoundedAndStable()
    testS127UsageSeriesRouteAnswersDailyWeeklyMonthly()
    testS127UsageSeriesRouteRefusesWhatItDoesNotServe()
    testS127UsageSeriesRouteIsWiredOnBothLanesAndTheCLI()
    testS127DashboardServerPageAppAndDocsCarryTheHistory()
    testS127UnknownRouteCoverageIsActionableWithoutInventingAttribution()
    testS131HistoryCarriesEachMachineAlone()
}

// A Hermes task row without a provider and endpoint has measured usage, not
// proof of which service billed it. The API must say why attribution is partial.
private func testS127UnknownRouteCoverageIsActionableWithoutInventingAttribution() {
    let root = S127.scratch("unknown-route")
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("usage-ledger.db").path
    do {
        let writer = try UsageLedgerStore(path: path)
        try writer.registerInstallation(installationID: "inst-local", machineID: S127.localMachine,
                                        createdAtMs: 1_770_000_000_000)
        let unknown = UsageBillingRouteRules.route(provider: "", baseURL: "", billingMode: "")
        s127Expect(unknown.providerID == "unknown" && unknown.billingClass == .unknown,
                   "empty route evidence never attributes a DeepSeek model by its name")
        _ = try writer.apply(facts: [
            S127.dayFact("task-unknown", day: "2026-09-23", source: "s127-hermes-probe", harness: .hermes,
                         provider: unknown.providerID, model: "deepseek-flash", billing: unknown.billingClass,
                         tokens: 200, calls: 1),
            S127.dayFact("known-route", day: "2026-09-23", source: "s127-hermes-probe", harness: .hermes,
                         provider: "deepseek", model: "deepseek-flash", billing: .meteredAPI,
                         tokens: 500, calls: 1),
        ], cursor: nil)
        writer.close()
        let store = try UsageLedgerStore.openReadOnly(path: path)
        defer { store.close() }
        let service = S127.service(store)
        let base = "/v1/usage?grain=day&from=2026-09-23&to=2026-09-23&source=s127-hermes-probe"
        func checkGap(_ target: String, expected: Bool) {
            let response = S127.ask(service, target)
            let coverage = response.document["coverage"] as? [String: Any] ?? [:]
            let reasons = coverage["reasons"] as? [String] ?? []
            s127Expect(reasons.contains("route_evidence_missing") == expected,
                       "route diagnostic matches visible unknown rows for \(target): \(reasons)")
            s127Expect(response.status == 200 && response.document["outcome"] as? String == (expected ? "partial" : "ok"),
                       "attribution gap is partial, known route complete")
        }
        checkGap(base + "&provider=unknown&group=model", expected: true)
        checkGap(base + "&group=provider", expected: true)
        checkGap(base + "&provider=deepseek&group=model", expected: false)
    } catch {
        s127Expect(false, "unknown-route fixture failed: \(error)")
    }
}

// s131 (owner): picking one Mac on the web dashboard showed the same history
// as "All machines", because the document only carried per-dimension totals.
// Each machine now has its own days/weeks slice in the document's series
// indexes; the slices add up to the whole, and one Mac's provider breakdown
// holds only its own facts.
private func testS131HistoryCarriesEachMachineAlone() {
    let root = S127.scratch("machines")
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, store) = S127.seededLedger(root)
    defer { store.close() }
    guard let built = try? UsageHistoryDocument.build(store: store, measurementSources: S127.sources,
                                                      localMachineID: S127.localMachine, now: S127.now) else {
        s127Expect(false, "the history document builds"); return
    }
    let doc = built.document
    let metrics = doc["metrics"] as? [String] ?? []
    let tokens = metrics.firstIndex(of: "tokens")!
    let slices = doc["machines"] as? [String: [String: Any]] ?? [:]
    s127Expect(slices.count == 2, "one slice per machine (\(slices.count))")
    let machineSeries = ((doc["dimensions"] as? [String: Any])?["machine"] as? [String: Any])?["series"] as? [[String: Any]] ?? []
    s127Expect(Set(slices.keys) == Set(machineSeries.compactMap { $0["key"] as? String }),
               "slices are keyed by the machine dimension's own series keys")
    func dayTotal(_ days: [[String: Any]]) -> Int64 {
        days.reduce(Int64(0)) { $0 + (($1["total"] as? [Int64])?[tokens] ?? 0) }
    }
    let allDays = doc["days"] as? [[String: Any]] ?? []
    let sliceDays = slices.values.map { $0["days"] as? [[String: Any]] ?? [] }
    s127Expect(sliceDays.map(dayTotal).reduce(0, +) == dayTotal(allDays), "the slices add up to the whole")
    guard let other = sliceDays.first(where: { $0.map { $0["day"] as? String ?? "" } == ["2026-09-22"] }) else {
        s127Expect(false, "the other Mac's slice holds only its own day"); return
    }
    s127Expect(dayTotal(other) == 5_000, "the other Mac's slice carries its own tokens only")
    let providerParts = other.first?["provider"] as? [[Int64]] ?? []
    s127Expect(providerParts.count == 1, "one Mac's provider breakdown holds only its own provider")
    let local = slices.values.first { ($0["days"] as? [[String: Any]] ?? []).count == 3 }
    s127Expect((local?["weeks"] as? [[String: Any]] ?? []).first?["week"] as? String == "2026-W30",
               "a Mac's week-only totals stay in its own slice")
}

// 1 — labels.
private func testS127LabelsNormalizeProvidersAndRefuseUnsafeModelIds() {
    let providers: [(String, String)] = [
        ("openai-codex", "openai"), ("openAI", "openai"), ("claude-subscription-directsdk-experimental", "anthropic"),
        ("anthropic", "anthropic"), ("zai-coding-plan", "zai"), ("z-ai", "zai"), ("kimi-code-plan-global", "kimi"),
        ("kimi-coding", "kimi"), ("deepseek", "deepseek"), ("lab-node-local", "local"), ("custom", "custom"),
        ("unknown", "unknown"), ("hermes", "unknown"), ("", "unknown"), ("openrouter", "openrouter"),
    ]
    for (raw, key) in providers {
        s127Expect(UsageHistoryLabels.provider(raw).key == key, "provider \(raw) normalizes to \(key)")
    }
    s127Expect(UsageHistoryLabels.provider("/Users/x/provider").key == UsageHistoryLabels.otherKey,
               "a path-shaped provider folds into Other")
    s127Expect(UsageHistoryLabels.model("gpt-5.6-sol").label == "gpt-5.6-sol", "a model id is its own label")
    s127Expect(UsageHistoryLabels.model("z-ai/glm-5.3-flash").label == "z-ai/glm-5.3-flash", "a routed model id stays readable")
    s127Expect(UsageHistoryLabels.model("claude-opus-5-5[1m]").label == "claude-opus-5-5[1m]", "the [1m] variant is legal")
    for unsafe in ["/Users/someone/models/x.gguf", "~/models/x", "sk-live-abc", String(repeating: "a", count: 81),
                   "0123456789abcdef0123456789abcdef", "model\nwith newline", "a//b", "x.claude-y"] {
        s127Expect(UsageHistoryLabels.model(unsafe).key.hasPrefix("model-"),
                   "an unsafe model id has an explicit privacy label: \(unsafe.prefix(20))")
    }
    s127Expect(UsageHistoryLabels.tool("codexCLI").label == "Codex CLI" && UsageHistoryLabels.tool("bogus").key == "unknown",
               "tools are labelled and an unknown harness is unknown")
    s127Expect(UsageHistoryLabels.billing("meteredAPI").label == "Metered API", "billing classes are labelled")
}

// 2 — slots by entity, never by rank; the eighth series is "Other".
private func testS127SeriesColorsFollowTheEntityAndFoldAnEighthIntoOther() {
    let tools = UsageHistorySeriesSelection.select(
        dimension: .tool, totals: ["opencode": 900, "claudeCode": 10, "codexCLI": 500, "hermes": 50],
        labels: [:]
    )
    let slots = Dictionary(uniqueKeysWithValues: tools.series.map { ($0.key, $0.slot) })
    s127Expect(slots["claudeCode"] == 0 && slots["codexCLI"] == 4 && slots["hermes"] == 5 && slots["opencode"] == 3,
               "each tool wears its identity slot whatever its rank")
    s127Expect(tools.series.map(\.key) == ["opencode", "codexCLI", "hermes", "claudeCode"], "series are listed by rank")
    s127Expect(tools.folded.isEmpty && !tools.series.contains { $0.key == "other" }, "no Other when nothing folds")

    var totals: [String: Int64] = [:]
    for index in 0..<10 { totals["model-\(index)"] = Int64(1_000 - index) }
    let models = UsageHistorySeriesSelection.select(dimension: .model, totals: totals, labels: [:])
    s127Expect(models.series.count == 10 && !models.series.contains { $0.key == "other" },
               "all model series retained using the fixed palette")
    s127Expect(models.folded.isEmpty, "no models hidden in Other")
    s127Expect(Set(models.series.compactMap(\.slot)) == Set(0..<7), "the seven kept series use seven distinct slots")
    s127Expect(UsageHistorySeriesSelection.paletteSlots == 7, "the palette has seven validated hues")

    let ranked = UsageHistorySeriesSelection.select(dimension: .provider,
                                                    totals: ["openai": 5, "anthropic": 9, "zai": 7], labels: [:])
    let reranked = UsageHistorySeriesSelection.select(dimension: .provider,
                                                      totals: ["openai": 90, "anthropic": 1, "zai": 7], labels: [:])
    s127Expect(Dictionary(uniqueKeysWithValues: ranked.series.map { ($0.key, $0.slot) })
                == Dictionary(uniqueKeysWithValues: reranked.series.map { ($0.key, $0.slot) }),
               "a provider keeps its color when its rank changes")
}

// 3 — the document matches the ledger, and week-only facts stay their own grain.
private func testS127HistoryDocumentMatchesTheLedgerAndKeepsGrainsApart() {
    let root = S127.scratch("doc")
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, store) = S127.seededLedger(root)
    defer { store.close() }
    guard let built = try? UsageHistoryDocument.build(store: store, measurementSources: S127.sources,
                                                      localMachineID: S127.localMachine, now: S127.now) else {
        s127Expect(false, "the history document builds over a seeded ledger"); return
    }
    let doc = built.document
    s127Expect(doc["generator"] as? String == "visualizer.usage-history" && doc["schemaVersion"] as? Int == 1,
               "the document names its generator and schema")
    s127Expect(doc["firstDay"] as? String == "2026-07-20", "the first day is the Monday of the earliest week-only week")
    s127Expect(doc["lastDay"] as? String == "2026-09-24", "the last day is today in the accounting zone")
    let metrics = doc["metrics"] as? [String] ?? []
    s127Expect(metrics == UsageHistoryMetrics.order, "the metric order is stated in the document")
    let tokensIndex = metrics.firstIndex(of: "tokens")!

    let days = doc["days"] as? [[String: Any]] ?? []
    s127Expect(days.map { $0["day"] as? String ?? "" } == ["2026-09-15", "2026-09-16", "2026-09-22", "2026-09-23"],
               "one entry per day with facts, in order")
    let dayTokens = days.reduce(Int64(0)) { $0 + (($1["total"] as? [Int64])?[tokensIndex] ?? 0) }

    // The same sum straight from the ledger's own bounded query.
    let filter = UsageLedgerFilter(grain: .day, periodFrom: "2026-07-20", periodTo: "2026-09-24", measurementSources: S127.sources)
    let direct = (try? store.query(filter, grouping: [], limit: 10))?.aggregates.first?.counters.totalTokens ?? -1
    s127Expect(dayTokens == direct && direct == 9_700, "day totals equal the ledger's own day query (\(dayTokens) vs \(direct))")

    let weeks = doc["weeks"] as? [[String: Any]] ?? []
    s127Expect(weeks.count == 1 && weeks.first?["week"] as? String == "2026-W30"
                && weeks.first?["weekOnly"] as? Bool == true && weeks.first?["start"] as? String == "2026-07-20",
               "the W30 week-only total is its own flagged entry")
    s127Expect(!weeks.contains { $0["week"] as? String == "2026-W38" },
               "a week total for a (week, tool) that has day facts is dropped, never double counted")
    s127Expect((weeks.first?["total"] as? [Int64])?[tokensIndex] == 40_000, "the week-only entry keeps its own total")

    // Every dimension's parts sum to the entry total.
    for entry in days + weeks {
        let total = (entry["total"] as? [Int64])?[tokensIndex] ?? -1
        for dimension in UsageHistoryDimension.allCases {
            let rows = entry[dimension.rawValue] as? [[Int64]] ?? []
            let sum = rows.reduce(Int64(0)) { $0 + $1[tokensIndex + 1] }
            s127Expect(sum == total, "\(dimension.rawValue) parts sum to the entry total")
        }
    }

    // Money kinds stay separate columns.
    let first = days[0]["total"] as? [Int64] ?? []
    s127Expect(first[metrics.firstIndex(of: "subscriptionEquivalentMicros")!] == 2_000_000
                && first[metrics.firstIndex(of: "actualAPIMicros")!] == 0, "subscription equivalent is never spend")
    let hermesDay = days[3]["total"] as? [Int64] ?? []
    s127Expect(hermesDay[metrics.firstIndex(of: "actualAPIMicros")!] == 250_000, "real API spend is its own column")

    // Total at API prices: per fact, actual else estimated else subscription
    // equivalent — the Hermes fact's 900_000 estimate and 40_000 reported
    // amount are NOT added to its 250_000 actual.
    let priceIndex = metrics.firstIndex(of: "apiPriceMicros")!
    s127Expect(hermesDay[priceIndex] == 250_000, "a fact with actual + estimate counts its actual once")
    s127Expect(first[priceIndex] == 2_000_000, "a subscription fact counts its API-price equivalent")
    let dayPrice = days.reduce(Int64(0)) { $0 + (($1["total"] as? [Int64])?[priceIndex] ?? 0) }
    s127Expect(dayPrice == 3_796_500, "day facts at API prices: 2.00 + 1.50 + 0.25 plus the missing Fable estimate 0.0465 USD (got \(dayPrice))")
    s127Expect((weeks.first?["total"] as? [Int64])?[priceIndex] == 9_000_000, "a week-only total carries its own figure")
    for entry in days + weeks {
        let total = (entry["total"] as? [Int64])?[priceIndex] ?? -1
        for dimension in UsageHistoryDimension.allCases {
            let rows = entry[dimension.rawValue] as? [[Int64]] ?? []
            s127Expect(rows.reduce(Int64(0)) { $0 + $1[priceIndex + 1] } == total,
                       "\(dimension.rawValue) API-price parts sum to the entry total")
        }
    }

    // Dimensions, labels, machines.
    let dimensions = doc["dimensions"] as? [String: Any] ?? [:]
    func series(_ name: String) -> [[String: Any]] { (dimensions[name] as? [String: Any])?["series"] as? [[String: Any]] ?? [] }
    s127Expect(Set(series("provider").compactMap { $0["key"] as? String }) == ["anthropic", "openai", "deepseek"],
               "providers are normalized families")
    s127Expect(series("model").contains { ($0["key"] as? String)?.hasPrefix("model-") == true }, "the unsafe model has a named privacy reason")
    let machines = series("machine")
    s127Expect(machines.contains { $0["label"] as? String == "This Mac" } && machines.contains { $0["label"] as? String == "Mac 2" },
               "this Mac is named and the other machine is numbered")
    s127Expect(machines.allSatisfy { ($0["key"] as? String)?.hasPrefix("machine-") == true }, "machine keys are pseudonyms")

    let coverage = doc["coverage"] as? [String: Any] ?? [:]
    let reasons = coverage["reasons"] as? [String] ?? []
    s127Expect(coverage["state"] as? String == "partial" && reasons.contains("some_measurements_are_lower_bounds")
                && reasons.contains("some_weeks_exist_only_as_weekly_totals")
                && reasons.contains("calls_not_recorded_by_every_source"),
               "coverage states the lower bound, the week-only weeks and the unrecorded calls")
}

// 4 — privacy and bounds.
private func testS127HistoryDocumentIsPrivateBoundedAndStable() {
    let root = S127.scratch("privacy")
    defer { try? FileManager.default.removeItem(at: root) }
    let (path, store) = S127.seededLedger(root)
    defer { store.close() }
    let before = try? Data(contentsOf: URL(fileURLWithPath: path))
    guard let built = try? UsageHistoryDocument.build(store: store, measurementSources: S127.sources,
                                                      localMachineID: S127.localMachine, now: S127.now),
          let text = String(data: built.json, encoding: .utf8) else {
        s127Expect(false, "the history document builds"); return
    }
    s127Expect(ReadOnlyQueryPrivacy.scan(built.document).isEmpty, "the document passes the read-only redaction union")
    for leak in [S127.localMachine, S127.otherMachine, "inst-local", "inst-other", "/Users/", "private.gguf",
                 "s127-claude-probe", ".claude", "c1", "sourceEventID"] {
        s127Expect(!text.contains("\"\(leak)\"") && !text.contains(leak + "\""), "the document never carries \(leak)")
    }
    s127Expect(built.json.count <= UsageHistoryDocument.maximumBytes, "the document is inside its byte bound")
    s127Expect(UsageHistoryDocument.maximumBytes == 4 * 1024 * 1024, "the bound is 4 MiB (mirrored by the server)")
    let again = try? UsageHistoryDocument.build(store: store, measurementSources: S127.sources,
                                                localMachineID: S127.localMachine, now: S127.now)
    s127Expect(again?.json == built.json, "the same ledger and instant produce the same bytes")
    s127Expect(before == (try? Data(contentsOf: URL(fileURLWithPath: path))), "building never writes to the ledger")

    // An empty ledger is an empty history, never a fabricated zero day.
    let emptyRoot = S127.scratch("empty")
    defer { try? FileManager.default.removeItem(at: emptyRoot) }
    let emptyPath = emptyRoot.appendingPathComponent("usage-ledger.db").path
    if let writer = try? UsageLedgerStore(path: emptyPath) { writer.close() }
    if let empty = try? UsageLedgerStore.openReadOnly(path: emptyPath),
       let built = try? UsageHistoryDocument.build(store: empty, measurementSources: S127.sources,
                                                   localMachineID: nil, now: S127.now) {
        s127Expect((built.document["days"] as? [Any])?.isEmpty == true && built.document["firstDay"] == nil,
                   "an empty ledger has no days and no first day")
        empty.close()
    } else {
        s127Expect(false, "an empty ledger still builds a document")
    }
    s127Expect((try? UsageHistoryDocument.build(store: store, measurementSources: [], localMachineID: nil, now: S127.now)) == nil,
               "no implicit every-source read")
}

// 5 — the API series.
private func testS127UsageSeriesRouteAnswersDailyWeeklyMonthly() {
    let root = S127.scratch("series")
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, store) = S127.seededLedger(root)
    defer { store.close() }
    let service = S127.service(store)

    // A bare call is legal: the default is the last twelve weeks.
    let bare = S127.ask(service, "/v1/usage/series")
    s127Expect(bare.status == 200 && bare.document["grain"] as? String == "week", "a bare call answers weekly")
    s127Expect((bare.document["periods"] as? [String])?.count == 12 && (bare.document["periods"] as? [String])?.last == "2026-W39",
               "the default is the last twelve weeks ending with this one")
    s127Expect(bare.document["outcome"] as? String == "partial", "a lower-bound fact makes the answer partial")

    // Weekly by tool: W30 carries the week-only fact, W38 does not double count.
    let weekly = S127.ask(service, "/v1/usage/series?grain=week&from=2026-W30&to=2026-W39&group=harness")
    s127Expect(weekly.status == 200 && weekly.document["groupBy"] as? String == "harness", "a weekly series by harness answers")
    let totals = weekly.document["totals"] as? [[String: Any]] ?? []
    func tokens(_ point: [String: Any]?) -> Int64 { ((point?["tokens"] as? [String: Any])?["totalTokens"] as? Int64) ?? -1 }
    let w30 = totals.first { $0["period"] as? String == "2026-W30" }
    let w38 = totals.first { $0["period"] as? String == "2026-W38" }
    s127Expect(tokens(w30) == 40_000 && w30?["includesWeekLevelFacts"] as? Bool == true, "W30 is the flagged weekly total")
    s127Expect(tokens(w38) == 4_000 && w38?["includesWeekLevelFacts"] == nil, "W38 is its day facts only")
    let series = weekly.document["series"] as? [[String: Any]] ?? []
    s127Expect(Set(series.compactMap { $0["key"] as? String }) == ["claudeCode", "codexCLI", "hermes"], "one series per tool")

    // Monthly sums equal the weekly and the ledger.
    let monthly = S127.ask(service, "/v1/usage/series?grain=month&from=2026-07&to=2026-09")
    let months = monthly.document["totals"] as? [[String: Any]] ?? []
    s127Expect(months.map { $0["period"] as? String ?? "" } == ["2026-07", "2026-09"], "July (W30's Thursday) and September")
    s127Expect(tokens(months.last) == 9_700, "September sums its day facts")
    s127Expect(months.last?["apiPriceTotalMicros"] as? Int64 == 3_796_500
                && months.last?["apiPriceTotalUSD"] as? Double == 3.7965,
               "each point states the total at API prices, deduplicated per fact")
    s127Expect(months.first?["apiPriceTotalMicros"] as? Int64 == 9_000_000, "the week-only total carries it too")

    // Daily: week-only facts are never split into days, and that is stated.
    let daily = S127.ask(service, "/v1/usage/series?grain=day&from=2026-07-01&to=2026-09-24&group=provider")
    let reasons = ((daily.document["coverage"] as? [String: Any])?["reasons"] as? [String]) ?? []
    s127Expect(daily.status == 200 && reasons.contains("week_level_facts_not_split_into_days"),
               "a day series states that week-level facts were left out")
    let dayTotal = (daily.document["totals"] as? [[String: Any]] ?? []).reduce(Int64(0)) { $0 + tokens($1) }
    s127Expect(dayTotal == 9_700, "the daily series sums to the ledger's day facts")

    // Money kinds stay separate; filters narrow.
    let spend = S127.ask(service, "/v1/usage/series?grain=month&last=1&billing=meteredAPI")
    let money = ((spend.document["totals"] as? [[String: Any]])?.first?["moneyMicrosByKind"] as? [String: Any]) ?? [:]
    s127Expect(money["actualAPI"] as? Int64 == 250_000 && money["estimatedAPI"] as? Int64 == 900_000,
               "a metered filter answers only metered facts, with money by kind")
    s127Expect((spend.document["totals"] as? [[String: Any]])?.first?["apiPriceTotalMicros"] as? Int64 == 250_000,
               "and its API-price total is the actual, not actual + estimate")
    let machine = S127.ask(service, "/v1/usage/series?grain=month&last=2&group=machine")
    let machineKeys = (machine.document["series"] as? [[String: Any]] ?? []).compactMap { $0["key"] as? String }
    s127Expect(machineKeys.count == 2 && machineKeys.allSatisfy { $0.hasPrefix("machine-") }, "machine keys are pseudonyms")

    // An empty range is `empty`, never zero.
    let nothing = S127.ask(service, "/v1/usage/series?grain=day&from=2026-01-01&to=2026-01-31")
    s127Expect(nothing.status == 200 && nothing.document["outcome"] as? String == "empty"
                && (nothing.document["totals"] as? [Any])?.isEmpty == true, "an empty range answers empty")
}

// 6 — refusals.
private func testS127UsageSeriesRouteRefusesWhatItDoesNotServe() {
    let root = S127.scratch("refuse")
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, store) = S127.seededLedger(root)
    defer { store.close() }
    let service = S127.service(store)
    let cases: [(String, Int, String)] = [
        ("/v1/usage/series?grain=year", 400, "unknown_grain"),
        ("/v1/usage/series?grain=day&last=401", 400, "last_over_bound"),
        ("/v1/usage/series?grain=week&last=58", 400, "last_over_bound"),
        ("/v1/usage/series?grain=month&last=14", 400, "last_over_bound"),
        ("/v1/usage/series?last=0", 400, "malformed_last"),
        ("/v1/usage/series?from=2026-09-01", 400, "period_needs_from_and_to"),
        ("/v1/usage/series?from=2026-09-01&to=2026-09-02&last=2", 400, "period_and_last_are_exclusive"),
        ("/v1/usage/series?grain=day&from=2026-W30&to=2026-W31", 400, "malformed_period_key"),
        ("/v1/usage/series?grain=day&from=2025-01-01&to=2026-09-01", 400, "period_range_over_bound"),
        ("/v1/usage/series?grain=day&from=2026-09-02&to=2026-09-01", 400, "period_keys_out_of_order"),
        ("/v1/usage/series?group=session", 400, "series_grouping_not_served"),
        ("/v1/usage/series?group=day", 400, "series_grouping_not_served"),
        ("/v1/usage/series?group=model&group=provider", 400, "too_many_groupings"),
        ("/v1/usage/series?page-size=5", 400, "unsupported_request"),
        ("/v1/usage/series?model=gpt-5.6-sol", 400, "unsupported_request"),
        ("/v1/usage/series?bogus=1", 400, "unknown_parameter_bogus"),
        ("/v1/usage?grain=day&from=2026-09-01&to=2026-09-02&source=x&last=3", 400, "unknown_parameter_last"),
    ]
    for (target, status, code) in cases {
        let answer = S127.ask(service, target)
        s127Expect(answer.status == status && answer.code == code,
                   "\(target) refuses with \(code) (got \(answer.status) \(answer.code ?? "nil"))")
    }
    // Absent facades are unavailable, never an empty answer.
    s127Expect(S127.ask(S127.service(nil), "/v1/usage/series").code == "ledger_unavailable", "no ledger is unavailable")
    s127Expect(S127.ask(S127.service(store, sources: []), "/v1/usage/series").code == "series_sources_unavailable",
               "no configured source set is unavailable, never an every-source read")
    // A caller's own source list narrows the answer.
    let narrowed = S127.ask(S127.service(store, sources: []), "/v1/usage/series?grain=month&last=1&source=s127-codex-probe")
    let tokens = (((narrowed.document["totals"] as? [[String: Any]])?.first?["tokens"] as? [String: Any])?["totalTokens"] as? Int64)
    s127Expect(narrowed.status == 200 && tokens == 5_000, "a requested source answers only that source")
    s127Expect((narrowed.document["filters"] as? [String: Any])?["sourceSet"] as? String == "requested", "and says so")
}

// 7 — routes, paired lane, CLI.
private func testS127UsageSeriesRouteIsWiredOnBothLanesAndTheCLI() {
    s127Expect(ReadOnlyRoute.resolve(localPath: "/v1/usage/series")?.route == .usageSeries, "the local route resolves")
    s127Expect(ReadOnlyRoute.resolve(localPath: "/v1/usage")?.route == .usage, "and /v1/usage is unchanged")
    s127Expect(ReadOnlyRoute.usageSeries.scope == .queryRollup, "the series is a rollup read")

    // Other routes' canonical filters (cursor and cache bindings) are unchanged.
    let usage = ReadOnlyQueryRequest(route: .usage, grain: .day, periodFrom: "2026-09-01", periodTo: "2026-09-02",
                                     measurementSources: ["x"])
    s127Expect(!usage.canonicalFilter.contains("seriesGrain") && !usage.canonicalFilter.contains("last="),
               "the series fields never enter another route's canonical filter")
    let a = ReadOnlyQueryRequest(route: .usageSeries, seriesGrain: .week, last: 4)
    let b = ReadOnlyQueryRequest(route: .usageSeries, seriesGrain: .month, last: 4)
    s127Expect(a.canonicalFilterDigest != b.canonicalFilterDigest, "two different series never share a cache key")

    // #192: `visualizer series` (the retired visualizer-api's series).
    if case .run(let invocation) = VisualizerCLIParser.parse(["series", "--grain", "month", "--last", "6", "--group", "provider"]),
       case .success(let request) = AppControlQuery.request(for: invocation.spec.id, args: invocation.requestArgs) {
        s127Expect(request.route == .usageSeries && request.seriesGrain == .month && request.last == 6,
                   "visualizer series asks the usage-series question with its flags")
    } else {
        s127Expect(false, "the series command parses")
    }
    if let spec = VisualizerCommands.all.first(where: { $0.id == "series" }) {
        s127Expect(VisualizerCLIRender.helpText(.command(spec)).contains("--grain"), "the help text states the command")
    } else {
        s127Expect(false, "series is in the command table")
    }
}

// 8 — the dashboard server, page, app wiring and docs.
private func testS127DashboardServerPageAppAndDocsCarryTheHistory() {
    let server = s127Source("dashboard/server.py")
    for literal in ["USAGE_HISTORY_PATH = Path.home() / \"Library\" / \"Application Support\" / \"visualizer\" / \"usage-history.json\"",
                    "MAX_USAGE_HISTORY_BYTES = 4 * 1024 * 1024", "USAGE_HISTORY_GENERATOR = \"visualizer.usage-history\"",
                    "elif self.path == \"/api/usage-history\":", "self.send_usage_history(head_only=True)",
                    "def _read_usage_history(path=None):"] {
        s127Expect(server.contains(literal), "dashboard/server.py carries \(literal)")
    }
    s127Expect(UsageHistoryDocument.generator == "visualizer.usage-history"
                && UsageHistoryDocument.fileName == "usage-history.json", "the server and the app agree on the file")

    let page = s127Source("dashboard/index.html")
    s127Expect(page.contains("<section class=\"history\" id=\"usageHistory\" aria-label=\"Usage history\" hidden></section>"),
               "the page carries the usage-history section")
    s127Expect(page.contains("history-contract:start") && page.contains("const HISTORY_API = \"/api/usage-history\";"),
               "the chart reads only its own route through a delimited contract")
    s127Expect(page.contains("prefers-reduced-motion"), "reduced motion is still honoured")
    let paletteLine = page.split(separator: "\n").first { $0.contains("const HISTORY_PALETTE = [") } ?? ""
    s127Expect(paletteLine.components(separatedBy: "#").count - 1 == UsageHistorySeriesSelection.paletteSlots,
               "the page palette has exactly the slots Core assigns")
    s127Expect(!page.contains("cdn.jsdelivr") && !page.contains("cdnjs") && !page.contains("<script src=\"http"),
               "the chart is hand-rolled SVG with no external script")
    s127Expect(s127Source("dashboard/test_usage_history.mjs").contains("history-contract"), "the Node suite runs the contract")
    s127Expect(s127Source("dashboard/test_server.py").contains("class UsageHistoryRouteTests"), "the route has server tests")

    let publisher = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/UsageHistoryPublisher.swift")
    // The writes live in Core (#150): the history document in
    // `UsageHistoryPublication`, the peer usage file in `PeerUsagePublication`.
    // The publisher builds the history lane and drives both on its timer.
    let historyCore = s127Source("Sources/ClaudeVisualizerCore/UsageHistoryPublication.swift")
    let peerCore = s127Source("Sources/ClaudeVisualizerCore/PeerUsagePublication.swift")
    s127Expect(publisher.contains("UsageHistoryPublication(") && publisher.contains("UsageHistoryPublication.interval")
                && publisher.contains("PeerUsageRefresh(") && publisher.contains("PeerUsagePublication()")
                && historyCore.contains("SecureAtomicFileWriter.write") && historyCore.contains("openReadOnly")
                && peerCore.contains("SecureAtomicFileWriter.write") && peerCore.contains("openReadOnly"),
               "the publisher reads read-only, writes privately and refreshes at most every ten minutes")
    let app = s127Source("visualizer/visualizer/ClaudeVisualizer/App.swift")
    s127Expect(app.contains("usageHistory.publishAtStartup()") && app.contains("usageHistory?.noteLedgerIngested()"),
               "the app publishes at startup and after ingestion")
    let exporter = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    s127Expect(!exporter.contains("usage-history") && !exporter.contains("UsageHistory"),
               "the peer-shared state export never carries the history")
    // #192: the series is answered in-app for `visualizer series` (the HTTP
    // coordinator is retired); the app router still reads the reports' allowlist.
    let router = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/AppControlRouter.swift")
    s127Expect(router.contains("seriesMeasurementSources: UsageReportCoordinator.measurementSources"),
               "the CLI series reads the same allowlist as the reports")
    s127Expect(!FileManager.default.fileExists(atPath: s127RepoRoot.appendingPathComponent("docs/READ-ONLY-API.md").path),
               "the retired HTTP API's document is gone")

    let docs = s127Source("docs/CLI.md")
    for literal in ["visualizer series", "--grain day|week|month", "--last N", "series_sources_unavailable"] {
        s127Expect(docs.contains(literal), "docs/CLI.md states \(literal)")
    }
    s127Expect(s127Source("docs/USAGE-REPORTS.md").contains("usage-history.json"), "the usage-reports doc names the history file")
    s127Expect(s127Source("dashboard/server.py").contains("/api/usage-history"), "public dashboard source defines the route")
}
