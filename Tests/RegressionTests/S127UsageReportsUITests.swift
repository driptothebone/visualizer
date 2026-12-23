import Foundation
import ClaudeVisualizerCore

// s127 — the redesigned Usage reports section: the pure headline / split /
// table / naming contract in Core, the read-only detail source against a real
// temp ledger, and source-level locks on the view (single-open rows, jargon
// kept off the main surface, the three color channels, the s127 picker fix).

func runS127UsageReportsUITests() {
    s127TestAPIPricePrecedenceNeverDoubleCounts()
    s127TestSummarySplitAndDelta()
    s127TestTableRowsMergeBillingClassDuplicatesAndOrderByCost()
    s127TestPresentationSnapshotMatchesLegacyMapping()
    s127TestMachineAndSessionNamesNeverShowAHash()
    s127TestDetailSourceReadsATempLedgerReadOnlyAndPseudonymises()
    s127TestHeadlinePicksOnePricePerFactWhenProvidersMix()
    s127TestUsageReportsViewSourceContract()
}

private func s127Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: s127 usage reports: \(message)\n", stderr)
        exit(1)
    }
}

private func s127Source(_ relativePath: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
}

private func s127Money(_ usd: Double) -> MicroUSD {
    (try? MicroUSD(Int64((usd * 1_000_000).rounded()))) ?? .zero
}

private func s127Totals(
    tokens: Int,
    calls: Int = 0,
    active: Int = 0,
    facts: Int = 1,
    money: [MoneyKind: Double] = [:]
) -> UsageReportTotals {
    UsageReportTotals(
        totalTokens: tokens,
        apiCalls: calls,
        activeMilliseconds: active,
        factCount: facts,
        moneyByKind: money.mapValues(s127Money),
        qualityCounts: [.reconstructed: facts]
    )
}

private func s127TestAPIPricePrecedenceNeverDoubleCounts() {
    // Recorded money (actual charge + subscription equivalent) wins; the
    // estimate is used ONLY when nothing was recorded, so one call is never
    // counted twice.
    let both = UsageReportDashboard.apiPrice(s127Totals(
        tokens: 10, money: [.actualAPI: 2, .subscriptionAPIEquivalent: 3, .estimatedAPI: 9]
    ))
    s127Expect(both.microUSD == 5_000_000 && !both.includesEstimate,
               "recorded money wins over an estimate of the same usage, got \(both)")
    let free = UsageReportDashboard.apiPrice(s127Totals(tokens: 10, money: [.actualAPI: 0, .estimatedAPI: 9]))
    s127Expect(free == .zero, "a recorded zero also rules out an estimate")
    let estimated = UsageReportDashboard.apiPrice(s127Totals(tokens: 10, money: [.estimatedAPI: 1.25]))
    s127Expect(estimated.microUSD == 1_250_000 && estimated.includesEstimate,
               "an estimate is used when nothing was recorded, and says so")
    let reported = UsageReportDashboard.apiPrice(s127Totals(tokens: 10, money: [.sourceReportedUnknown: 0.5]))
    s127Expect(reported.microUSD == 500_000 && reported.includesReported, "a source-reported amount is the last resort")
    s127Expect(!UsageReportDashboard.apiPrice(s127Totals(tokens: 10)).isPresent, "no money is no price, never $0.00")
}

private func s127Model(
    scope: UsageBillingScope = .both,
    overall: UsageReportTotals,
    unknown: UsageReportTotals = .zero,
    sections: [UsageReportSection] = []
) -> UsageReportReadModel {
    UsageReportReadModel(
        period: try! UsageReportPeriod.week("2026-W39"),
        periodStatus: .completed,
        billing: UsageBillingSelection(scope: scope, includesUnknownBucket: true),
        authority: .additive,
        measurementSources: ["hermes.session_model_usage.v1"],
        overall: overall,
        unknownBucket: unknown,
        sections: sections,
        generatedAt: Date(timeIntervalSince1970: 1_790_000_000)
    )
}

private func s127TestSummarySplitAndDelta() {
    let subscription = s127Totals(tokens: 800, calls: 8, facts: 4, money: [.subscriptionAPIEquivalent: 20])
    let metered = s127Totals(tokens: 150, calls: 2, facts: 2, money: [.estimatedAPI: 3])
    let local = s127Totals(tokens: 50, calls: 1, facts: 1)
    let unknown = s127Totals(tokens: 1_000, facts: 6)
    let details = UsageReportDetails(
        classTotals: [.subscriptionIncluded: subscription, .meteredAPI: metered,
                      .localSelfHosted: local, .unknown: unknown],
        payPerUse: .init(microUSD: 3_000_000, isEstimate: true),
        sessionCount: 3
    )
    let sessionRows = ["a", "b", "a"].map {
        UsageReportRow(dimension: .childSession, key: $0, label: $0, totals: s127Totals(tokens: 1), measurementSources: [])
    }
    let model = s127Model(
        overall: subscription.adding(metered).adding(local),
        unknown: unknown,
        sections: [UsageReportSection(dimension: .childSession, rows: sessionRows, truncated: false)]
    )
    let summary = UsageReportDashboard.summary(model: model, details: details)
    s127Expect(summary.totalTokens == 1_000, "the headline tokens are the scoped total, never the unknown bucket")
    s127Expect(summary.apiPrice.microUSD == 23_000_000 && summary.apiPrice.includesEstimate,
               "money is summed per billing class: a metered estimate is not hidden by a subscription equivalent")
    s127Expect(summary.payPerUse == UsageReportDashboard.Spend(microUSD: 3_000_000, isEstimate: true),
               "pay-per-use spend comes from the metered class only")
    s127Expect(UsageReportDashboard.summary(model: model, details: nil).payPerUse == nil,
               "no spend is inferred from the base report while the details are unavailable")
    s127Expect(summary.sessions == 2, "sessions are distinct session keys across billing classes, got \(String(describing: summary.sessions))")

    let apiOnly = UsageReportDashboard.summary(model: s127Model(scope: .api, overall: metered.adding(local)), details: details)
    s127Expect(apiOnly.apiPrice.microUSD == 3_000_000, "the API filter leaves subscription money out of the headline")

    let split = UsageReportDashboard.billingSplit(classTotals: details.classTotals, scope: .subscription)
    s127Expect(split.map(\.billingClass) == [.subscriptionIncluded, .meteredAPI, .localSelfHosted, .unknown],
               "the split keeps a stable order: subscription, pay-per-use, local, not classified")
    s127Expect(abs(split.reduce(0) { $0 + $1.fraction } - 1) < 0.000_001, "the split's fractions cover all usage")
    s127Expect(split.first { $0.billingClass == .subscriptionIncluded }?.isCounted == true
               && split.first { $0.billingClass == .meteredAPI }?.isCounted == false,
               "a class the filter leaves out stays visible but is marked not counted")
    s127Expect(UsageReportDashboard.billingSplit(classTotals: details.classTotals, scope: .both)
                .first { $0.billingClass == .unknown }?.isCounted == false,
               "the unknown class is never counted, whatever the filter")
    s127Expect(UsageReportDashboard.billingClassTitle(.unknown) == "Not classified"
               && UsageReportDashboard.billingClassTitle(.meteredAPI) == "API (pay-per-use)",
               "billing classes read in plain words")

    // Deltas: none against an empty previous period; active time only when
    // BOTH periods recorded it.
    s127Expect(UsageReportDashboard.delta(current: summary, previous: nil) == nil, "no previous period, no delta row")
    let emptyPrevious = UsageReportDashboard.summary(details: UsageReportDetails(), scope: .both)
    s127Expect(UsageReportDashboard.delta(current: summary, previous: emptyPrevious) == nil,
               "an empty previous period is not compared against (it would read as pure growth)")
    let previous = UsageReportDashboard.summary(
        details: UsageReportDetails(classTotals: [.subscriptionIncluded: s127Totals(tokens: 600, calls: 5, money: [.subscriptionAPIEquivalent: 25])]),
        scope: .both
    )
    s127Expect(previous.payPerUse == nil, "no metered money means no API-spend stat")
    let delta = UsageReportDashboard.delta(current: summary, previous: previous)
    s127Expect(delta?.tokens == 400 && delta?.apiPriceMicroUSD == -2_000_000 && delta?.calls == 6,
               "the delta is current minus previous, got \(String(describing: delta))")
    s127Expect(delta?.activeMilliseconds == nil, "active time is compared only when both periods recorded it")
    s127Expect(UsageReportDashboard.comparisonLabel(.week) == "vs last week"
               && UsageReportDashboard.comparisonLabel(.day) == "vs yesterday",
               "the comparison names the previous period")
}

private func s127TestTableRowsMergeBillingClassDuplicatesAndOrderByCost() {
    // The assembler appends one row per billing class, so "p01" arrives twice.
    let rows = [
        UsageReportRow(dimension: .profile, key: "p01", label: "p01",
                       totals: s127Totals(tokens: 100, money: [.subscriptionAPIEquivalent: 1]), measurementSources: []),
        UsageReportRow(dimension: .profile, key: "c001", label: "c001",
                       totals: s127Totals(tokens: 500), measurementSources: []),
        UsageReportRow(dimension: .profile, key: "p01", label: "p01",
                       totals: s127Totals(tokens: 50, money: [.actualAPI: 2]), measurementSources: []),
        UsageReportRow(dimension: .profile, key: nil, label: UsageReportRow.unattributedLabel,
                       totals: s127Totals(tokens: 10), measurementSources: []),
    ]
    let table = UsageReportDashboard.tableRows(UsageReportSection(dimension: .profile, rows: rows, truncated: false))
    s127Expect(table.count == 3, "one row per key: duplicates across billing classes merge, got \(table.count)")
    s127Expect(table.first?.key == "p01" && table.first?.totals.totalTokens == 150
               && table.first?.apiPrice.microUSD == 3_000_000,
               "the costliest row leads and carries both classes' tokens and money")
    s127Expect(table.map(\.key) == ["p01", "c001", nil], "then tokens decide, and the unattributed row sorts last")
    s127Expect(table.first?.barFraction == 1 && table[1].barFraction == 0,
               "bars follow the table's money when it has any")
    s127Expect(abs(table.reduce(0) { $0 + $1.share } - 1) < 0.000_001, "shares cover the table")
    s127Expect(table.first?.id == UsageReportDashboard.rowID(dimension: .profile, key: "p01"),
               "a row's id is stable (dimension + key), so the single-open state survives a reload")

    s127Expect(UsageReportDashboard.costSeverity(.init(recordedMicroUSD: 60_000_000), grain: .week) == .elevated
               && UsageReportDashboard.costSeverity(.init(recordedMicroUSD: 101_000_000), grain: .week) == .high
               && UsageReportDashboard.costSeverity(.init(recordedMicroUSD: 49_000_000), grain: .week) == .normal,
               "week bands are the weekly browser's own per-project bands (> $50, > $100)")
    s127Expect(UsageReportDashboard.costBandsUSD(.day).high < UsageReportDashboard.costBandsUSD(.week).high
               && UsageReportDashboard.costBandsUSD(.week).high < UsageReportDashboard.costBandsUSD(.month).high,
               "cost bands scale with the period")
    s127Expect(UsageReportDashboard.tableTitle(.childSession) == "Sessions"
               && UsageReportDashboard.unattributedRowLabel(.parentSession) == "No parent recorded",
               "tables and missing keys read in plain words")
}

private func s127TestPresentationSnapshotMatchesLegacyMapping() {
    let rows = [
        UsageReportRow(dimension: .model, key: "gpt-5.6-sol", label: "gpt-5.6-sol",
                       totals: s127Totals(tokens: 100), measurementSources: []),
        UsageReportRow(dimension: .model, key: "gpt-5.6-sol", label: "gpt-5.6-sol",
                       totals: s127Totals(tokens: 50), measurementSources: []),
        UsageReportRow(dimension: .model, key: "deepseek-v4", label: "deepseek-v4",
                       totals: s127Totals(tokens: 80), measurementSources: []),
    ]
    let section = UsageReportSection(dimension: .model, rows: rows, truncated: false)
    let model = s127Model(overall: s127Totals(tokens: 230), sections: [section])
    let oldSummary = UsageReportDashboard.summary(model: model, details: nil)
    let oldRows = UsageReportDashboard.tableRows(section)
        .filter { $0.totals.totalTokens > 0 || $0.apiPrice.isPresent }
    let snapshot = UsageReportPresentationSnapshot(
        model: model, details: nil, previousSummary: nil,
        sessionLabels: [:], machineLabels: [:], localMachineID: "mac-s127"
    )
    s127Expect(snapshot.summary == oldSummary && snapshot.delta == nil,
               "the precomputed headline equals the prior body mapping")
    s127Expect(snapshot.tables.count == 1 && snapshot.tables[0].rows == oldRows,
               "the precomputed table keeps the old merge, sort, and totals")
    s127Expect(snapshot.tables[0].labels[oldRows[0].id]?.title == ModelDisplayName.shortName(for: "gpt-5.6-sol"),
               "the precomputed label matches the old model label")
    let detailed = UsageReportDetails(classTotals: [
        .subscriptionIncluded: s127Totals(tokens: 150, money: [.subscriptionAPIEquivalent: 2]),
        .meteredAPI: s127Totals(tokens: 80, money: [.estimatedAPI: 1]),
    ])
    let previous = UsageReportDashboard.summary(details: detailed, scope: .both)
    let enriched = UsageReportPresentationSnapshot(
        model: model, details: detailed, previousSummary: previous,
        sessionLabels: [:], machineLabels: [:], localMachineID: "mac-s127"
    )
    let oldDetailedSummary = UsageReportDashboard.summary(model: model, details: detailed)
    s127Expect(enriched.summary == oldDetailedSummary
               && enriched.delta == UsageReportDashboard.delta(current: oldDetailedSummary, previous: previous),
               "the enriched snapshot preserves the prior price and comparison values")
}

private func s127TestMachineAndSessionNamesNeverShowAHash() {
    let local = HermesLedgerInstallationIdentity.machineID(hostName: "studio.local")
    let labels = UsageReportDashboard.machineLabels(
        keys: [local, "mac-bbbb", "mac-aaaa"], localMachineID: local, localName: "Studio Mac"
    )
    s127Expect(labels[local] == "Studio Mac", "this Mac is named from its own recomputed ledger digest")
    s127Expect(labels["mac-aaaa"] == "Other machine 1" && labels["mac-bbbb"] == "Other machine 2",
               "other machines are numbered in key order, got \(labels)")
    s127Expect(UsageReportDashboard.machineLabels(keys: ["mac-x"], localMachineID: local, localName: nil)["mac-x"] == "Other machine",
               "a single other machine is just 'Other machine' (#138)")
    s127Expect(UsageReportDashboard.machineLabels(keys: [local], localMachineID: local, localName: "  ")[local] == "This Mac",
               "a blank local name falls back to 'This Mac'")
    s127Expect(!labels.values.contains { $0.hasPrefix("mac-") }, "no machine label is ever the hash")

    let entry = UsageReportDashboard.SessionDirectoryEntry(
        rawID: "raw-session-1", tool: "Hermes", group: "p01", title: "  Refactor\nthe ledger ",
        startedAt: Date(timeIntervalSince1970: 1_790_000_000), isDelegated: false
    )
    let untitled = UsageReportDashboard.SessionDirectoryEntry(
        rawID: "raw-session-2", tool: "Hermes", group: "c001", title: nil, startedAt: nil, isDelegated: true
    )
    let wanted: Set<String> = [UsageReportPseudonym.make("raw-session-1"), UsageReportPseudonym.make("raw-session-2")]
    let resolved = UsageReportDashboard.sessionLabels(
        directory: [entry, untitled,
                    .init(rawID: "not-in-report", tool: "OpenCode", group: nil, title: "x", startedAt: nil, isDelegated: false)],
        wanted: wanted,
        timeZone: TimeZone(identifier: "America/New_York")!
    )
    s127Expect(resolved.count == 2, "only pseudonyms the report carries are resolved")
    let titled = resolved[UsageReportPseudonym.make("raw-session-1")]
    s127Expect(titled?.title == "Refactor the ledger" && titled?.subtitle?.hasPrefix("P01 · ") == true,
               "a titled session reads by its title, with its profile and start as the subtitle, got \(String(describing: titled))")
    s127Expect(resolved[UsageReportPseudonym.make("raw-session-2")]?.title == "C001 delegated task",
               "an untitled delegated session reads by its profile")
    for label in resolved.values {
        s127Expect(!label.title.contains("raw-session") && !(label.subtitle ?? "").contains("raw-session"),
                   "a raw session id never becomes a label")
    }
    let fallback = UsageReportDashboard.fallbackSessionLabel(
        pseudonym: UsageReportPseudonym.make("older"), profile: "s01", harness: "hermes"
    )
    s127Expect(fallback.title == "S01 session" && fallback.subtitle == nil
               && !fallback.title.contains(UsageReportPseudonym.prefix),
               "an unknown session reads as '<Profile> session', no short code, never the bare pseudonym (1.4.4)")
    s127Expect(UsageReportDashboard.harnessTitle("claudeCode") == "Claude Code"
               && UsageReportDashboard.harnessTitle("codexCLI") == "Codex CLI",
               "the Claude Code and Codex CLI harnesses are named for when their facts land")
}

private func s127TestDetailSourceReadsATempLedgerReadOnlyAndPseudonymises() {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-s127-usage-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledgerPath = root.appendingPathComponent("usage-ledger.db").path
    let source = HermesLedgerMeasurementSource.sessionModelUsage

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = AccountingCalendar.timeZone
    let noon = calendar.date(from: DateComponents(timeZone: AccountingCalendar.timeZone, year: 2026, month: 9, day: 22, hour: 12))!
    let sourceAt = Int64(noon.timeIntervalSince1970 * 1000)
    let previousNoon = calendar.date(byAdding: .day, value: -7, to: noon)!
    let previousAt = Int64(previousNoon.timeIntervalSince1970 * 1000)

    func fact(
        _ id: String, billing: BillingClass, profile: String, session: String?, parent: String? = nil,
        model: String, tokens: Int64, money: [UsageLedgerMoneyAmount] = [], at: Int64 = sourceAt
    ) -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: "s127-installation",
            measurementSource: source,
            sourceEventID: id,
            sourceRevision: 0,
            harness: .hermes,
            profileID: profile,
            parentSessionID: parent,
            childSessionID: session,
            provider: "openai-codex",
            model: model,
            billingClass: billing,
            quality: .reconstructed,
            periodGrain: .day,
            dayKey: AccountingCalendar.dayKey(forMs: at),
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens),
            money: money,
            sourceAtMs: at,
            observedAtMs: at
        )
    }

    do {
        let store = try UsageLedgerStore(path: ledgerPath)
        try store.registerInstallation(installationID: "s127-installation", machineID: "mac-s127", createdAtMs: sourceAt)
        _ = try store.apply(facts: [
            fact("f1", billing: .subscriptionIncluded, profile: "p01", session: "ses-root", model: "gpt-5.6-sol", tokens: 1_000,
                 money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: s127Money(4))]),
            fact("f2", billing: .subscriptionIncluded, profile: "p01", session: "ses-child", parent: "ses-root",
                 model: "gpt-5.6-terra", tokens: 400),
            fact("f3", billing: .meteredAPI, profile: "c001", session: "ses-other", model: "deepseek-v4", tokens: 300,
                 money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: s127Money(1.5))]),
            fact("f4", billing: .unknown, profile: "j001", session: "ses-mystery", model: "free-router", tokens: 700),
            fact("f5", billing: .subscriptionIncluded, profile: "p01", session: "ses-last-week", model: "gpt-5.6-sol",
                 tokens: 900, at: previousAt),
        ])
        store.close()
    } catch {
        s127Expect(false, "the s127 ledger fixture could not be written: \(error)")
        return
    }
    let before = (try? FileManager.default.contentsOfDirectory(atPath: root.path).sorted()) ?? []

    let detailSource = UsageReportDetailSource(ledgerPath: ledgerPath, measurementSources: [source])
    let period = try! UsageReportPeriod.week("2026-W39")
    guard let details = try? detailSource.read(period: period, scope: .both, includeBreakdowns: true) else {
        s127Expect(false, "the detail source reads a real temp ledger")
        return
    }
    s127Expect(details.classTotals[.subscriptionIncluded]?.totalTokens == 1_400
               && details.classTotals[.meteredAPI]?.totalTokens == 300
               && details.classTotals[.unknown]?.totalTokens == 700
               && details.classTotals[.localSelfHosted] == nil,
               "per-class totals cover every class, the unknown one included, got \(details.classTotals.mapValues(\.totalTokens))")
    s127Expect(details.sessionCount == 3, "distinct sessions across the scope's classes (unknown excluded)")
    let rootKey = UsageReportPseudonym.make("ses-root")
    s127Expect(details.innerShares[.profile]?["p01"]?.map(\.key) == ["gpt-5.6-sol", "gpt-5.6-terra"],
               "an expanded profile lists its models, largest first")
    s127Expect(details.innerShares[.childSession]?[rootKey]?.first?.key == "gpt-5.6-sol",
               "session rows are keyed by pseudonym, exactly like the report sections")
    s127Expect(details.innerShares[.parentSession] == nil
               && details.parentBySession[UsageReportPseudonym.make("ses-child")] == rootKey,
               "one session tree links delegated children to their starter without a not-delegated table")
    s127Expect(details.profileBySession[rootKey] == "p01" && details.harnessBySession[rootKey] == "hermes",
               "a session knows its profile and tool")
    s127Expect(details.unknownShares[.profile]?.first?.key == "j001", "what the unclassified bucket holds is listed")
    let rendered = "\(details)"
    for raw in ["ses-root", "ses-child", "ses-other", "ses-mystery"] {
        s127Expect(!rendered.contains("\"\(raw)\""), "the raw session id \(raw) never leaves the detail source")
    }

    let previous = try? detailSource.read(period: period.previous!, scope: .both, includeBreakdowns: false)
    s127Expect(previous?.classTotals[.subscriptionIncluded]?.totalTokens == 900 && previous?.innerShares.isEmpty == true,
               "a summary-only read of the previous week skips the breakdown queries")
    let after = (try? FileManager.default.contentsOfDirectory(atPath: root.path).sorted()) ?? []
    s127Expect(before == after, "the detail source writes nothing (no WAL/SHM sidecar, no new file): \(before) vs \(after)")

    // Same fixture, two publication paths: the old UI waited for both detail
    // queries; the new UI can paint after the base query and snapshot mapping.
    let benchmarkStart = DispatchTime.now().uptimeNanoseconds
    let reportSource = UsageReportLedgerSource(
        ledgerPath: ledgerPath, measurementSources: [source],
        billing: UsageBillingSelection(scope: .both, includesUnknownBucket: true)
    )
    let base = try? reportSource.readModel(
        scope: .local(installation: "s127-installation"), period: period,
        now: Date(timeIntervalSince1970: 1_800_000_000)
    )
    if let base {
        _ = UsageReportPresentationSnapshot(
            model: base, details: nil, previousSummary: nil,
            sessionLabels: [:], machineLabels: [:], localMachineID: "mac-s127"
        )
    }
    let firstPaint = DispatchTime.now().uptimeNanoseconds
    _ = try? detailSource.read(period: period, scope: .both, includeBreakdowns: true)
    _ = try? detailSource.read(period: period.previous!, scope: .both, includeBreakdowns: false)
    let legacyPaint = DispatchTime.now().uptimeNanoseconds
    s127Expect(base != nil, "the timing fixture produces a base report")
    print(String(format: "usage report fixture first paint: progressive %.2f ms; serial baseline %.2f ms",
                 Double(firstPaint - benchmarkStart) / 1_000_000,
                 Double(legacyPaint - benchmarkStart) / 1_000_000))

    let missing = UsageReportDetailSource(ledgerPath: root.appendingPathComponent("absent.db").path, measurementSources: [source])
    s127Expect((try? missing.read(period: period, scope: .both, includeBreakdowns: true)) == nil
               && !FileManager.default.fileExists(atPath: root.appendingPathComponent("absent.db").path),
               "a missing ledger is refused and never created")
}

/// #30, #49: the headline and spend each pick one price per fact before
/// summing. Only the headline includes the Gemini list-price equivalent.
private func s127TestHeadlinePicksOnePricePerFactWhenProvidersMix() {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-s127-mixed-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledgerPath = root.appendingPathComponent("usage-ledger.db").path
    let source = HermesLedgerMeasurementSource.sessionModelUsage
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = AccountingCalendar.timeZone
    let noon = calendar.date(from: DateComponents(timeZone: AccountingCalendar.timeZone, year: 2026, month: 9, day: 22, hour: 12))!
    let currentAt = Int64(noon.timeIntervalSince1970 * 1000)

    func micros(_ value: Int64) -> MicroUSD { (try? MicroUSD(value)) ?? .zero }
    // Only input tokens: no read-time estimate can join the stored amounts.
    func fact(_ id: String, provider: String, model: String, billing: BillingClass = .meteredAPI,
              money: [MoneyKind: Int64], at: Int64 = currentAt) -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: "s127-mixed", measurementSource: source, sourceEventID: id, sourceRevision: 0,
            harness: .hermes, profileID: "p01", parentSessionID: nil, childSessionID: "ses-\(id)",
            provider: provider, model: model, billingClass: billing, quality: .reconstructed, periodGrain: .day,
            dayKey: AccountingCalendar.dayKey(forMs: at), counts: UsageLedgerCounts(totalTokens: 100, inputTokens: 100),
            money: money.sorted { $0.key.rawValue < $1.key.rawValue }.map { UsageLedgerMoneyAmount(kind: $0.key, amount: micros($0.value)) },
            sourceAtMs: at, observedAtMs: at
        )
    }
    do {
        let store = try UsageLedgerStore(path: ledgerPath)
        try store.registerInstallation(installationID: "s127-mixed", machineID: "mac-s127", createdAtMs: currentAt)
        let previousAt = Int64(calendar.date(byAdding: .day, value: -7, to: noon)!.timeIntervalSince1970 * 1000)
        _ = try store.apply(facts: [
            // The review probe: a Gemini list-price equivalent and another
            // provider's estimate, both pay-per-use.
            fact("gemini", provider: "gemini", model: "gemini-4-neon", money: [.subscriptionAPIEquivalent: 60_000]),
            fact("other", provider: "deepseek", model: "deepseek-v4", money: [.estimatedAPI: 25_000]),
            // A recorded charge with the tool's own estimate: counted once,
            // as recorded.
            fact("charged", provider: "openai", model: "gpt-5.4", money: [.actualAPI: 10_000, .estimatedAPI: 500_000]),
            // An amount of unknown billing meaning only: counted as reported.
            fact("reported", provider: "openrouter", model: "free-router", money: [.sourceReportedUnknown: 4_000]),
            fact("none", provider: "deepseek", model: "deepseek-v4", money: [:]),
            // Another class: its estimate stays its own.
            fact("sub", provider: "openai-codex", model: "gpt-5.6-sol", billing: .subscriptionIncluded,
                 money: [.subscriptionAPIEquivalent: 7_000]),
            fact("previous-charge", provider: "openai", model: "gpt-5.4", money: [.actualAPI: 12_000], at: previousAt),
            fact("previous-estimate", provider: "deepseek", model: "deepseek-v4", money: [.estimatedAPI: 8_000], at: previousAt),
            fact("previous-free", provider: "openai", model: "gpt-5.4", money: [.actualAPI: 0, .estimatedAPI: 9_000], at: previousAt),
        ])
        store.close()
    } catch {
        s127Expect(false, "the mixed-provider ledger fixture could not be written: \(error)")
        return
    }
    let period = try! UsageReportPeriod.week("2026-W39")
    let reader = UsageReportDetailSource(ledgerPath: ledgerPath, measurementSources: [source])
    guard let details = try? reader.read(period: period, scope: .both, includeBreakdowns: true,
                                         projectAssignments: [:], projectGroups: [:]),
          let previous = try? reader.read(period: period.previous!, scope: .both, includeBreakdowns: false,
                                          projectAssignments: [:], projectGroups: [:]) else {
        s127Expect(false, "the detail source reads the mixed-provider ledger")
        return
    }
    let metered = UsageReportDashboard.APIPrice(recordedMicroUSD: 70_000, estimatedMicroUSD: 25_000,
                                                   reportedMicroUSD: 4_000, unpricedTokens: 100)
    s127Expect(details.classAPIPrice[.meteredAPI] == metered,
               "each metered fact is priced once before summing, got \(String(describing: details.classAPIPrice[.meteredAPI]))")
    s127Expect(UsageReportDashboard.apiPrice(details.classTotals[.meteredAPI] ?? .zero) == metered,
               "the billing split uses the same per-fact price as the headline")
    s127Expect(details.classAPIPrice[.subscriptionIncluded] == UsageReportDashboard.APIPrice(recordedMicroUSD: 7_000),
               "the subscription class keeps its own price")

    let both = UsageReportDashboard.summary(details: details, scope: .both)
    s127Expect(both.apiPrice == metered.adding(UsageReportDashboard.APIPrice(recordedMicroUSD: 7_000))
               && both.apiPrice.microUSD == 106_000 && both.apiPrice.includesEstimate && both.apiPrice.includesReported,
               "the headline counts the estimate and the reported amount next to recorded money, got \(both.apiPrice)")
    let model = s127Model(scope: .api, overall: details.classTotals[.meteredAPI] ?? .zero)
    let apiOnly = UsageReportDashboard.summary(model: model, details: details)
    s127Expect(apiOnly.apiPrice == metered, "the API-only headline is the metered per-fact sum, got \(apiOnly.apiPrice)")
    for scope in UsageBillingScope.allCases {
        let overall = scope.includedBillingClasses.reduce(UsageReportTotals.zero) {
            $0.adding(details.classTotals[$1] ?? .zero)
        }
        let current = UsageReportDashboard.summary(model: s127Model(scope: scope, overall: overall), details: details)
        let prior = UsageReportDashboard.summary(details: previous, scope: scope)
        if scope == .subscription {
            s127Expect(current.payPerUse == nil && prior.payPerUse == nil, "subscription hides spend in both periods")
        } else {
            s127Expect(current.payPerUse == UsageReportDashboard.Spend(microUSD: 35_000, isEstimate: true),
                       "\(scope) spend includes the charge and the other call's estimate, excluding equivalents and unknown amounts")
            s127Expect(prior.payPerUse == UsageReportDashboard.Spend(microUSD: 20_000, isEstimate: true),
                       "\(scope) previous spend picks each charge, including zero, before falling back to estimates")
        }
    }
}

private func s127TestUsageReportsViewSourceContract() {
    // The report and its breakdown (#211) are one page.
    let report = s127Source("visualizer/visualizer/ClaudeVisualizer/Views/UsageReportsView.swift")
    let explorer = s127Source("visualizer/visualizer/ClaudeVisualizer/Views/UsageExplorerView.swift")
    let view = report + explorer
    let weekly = s127Source("visualizer/visualizer/ClaudeVisualizer/Views/WeeklyDetailView.swift")
    let components = s127Source("visualizer/visualizer/ClaudeVisualizer/Views/ReportComponents.swift")
    let coordinator = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/UsageReportCoordinator.swift")
    let scanner = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    let detail = s127Source("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift")
    let exporter = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    s127Expect(!view.isEmpty && !components.isEmpty, "the view and the shared components exist")

    // Built from the weekly browser's own components, which the weekly view
    // renders too — one set of pieces, not look-alikes.
    for component in ["ReportStatItem(", "ReportDeltaItem(", "ReportCollapsibleSection(", "ReportMetricGrid",
                      "ReportDetailStat(", "ReportShareBarRow("] {
        s127Expect(view.contains(component), "the usage reports view renders \(component)")
    }
    for component in ["ReportStatItem(", "ReportDeltaItem(", "ReportCollapsibleSection(", "ReportMetricGrid(",
                      "ReportDetailStat(", "ReportShareBarRow("] {
        s127Expect(weekly.contains(component), "the weekly browser renders the shared \(component)")
    }

    // #211: every list is searchable and paged, and a row opens into
    // everything behind it. No list is cut to its largest rows.
    s127Expect(!explorer.isEmpty && report.contains("UsageExplorerView(model: explorer"), "the report renders the breakdown")
    for piece in ["text: $model.query", "UsageDrilldownPager(", "model.open($0)", "model.close(step.dimension)",
                  ".frame(height: Column.row)"] {
        s127Expect(explorer.contains(piece), "the breakdown carries \(piece)")
    }
    s127Expect(!report.contains("expandedRowID") && !report.contains("showAllRows"), "no second, unsearchable table remains")

    // The headline, split and plain-language unknown bucket.
    let snapshotSource = s127Source("Sources/ClaudeVisualizerCore/UsageReportPresentationSnapshot.swift")
    for piece in ["UsageReportDashboard.summary(model: model, details: details)", "UsageReportDashboard.delta("] {
        s127Expect(snapshotSource.contains(piece), "the off-main snapshot carries \(piece)")
    }
    for piece in ["UsageReportDashboard.billingSplit(", "\"Where it went\"", "aren't marked as subscription or",
                  "\"What's in it\"", "UsageReportDashboard.comparisonLabel("] {
        s127Expect(view.contains(piece), "the reports surface carries \(piece)")
    }
    // Jargon lives in "About these numbers", never on the main surface.
    s127Expect(view.contains("\"About these numbers\""), "accuracy and counting methods sit behind a disclosure")
    for jargon in ["Text(\"Difference between the two counting methods\")", "Text(\"Unknown billing type\")",
                   "Text(\"Accuracy\")", "Text(row.totals.qualityLabel)", "+ \\(rows.count - top.count) more in Details"] {
        s127Expect(!view.contains(jargon), "the main surface no longer prints \(jargon)")
    }
    let about = view.components(separatedBy: "private func aboutBlock").dropFirst().first ?? ""
    for kept in ["qualityBlock(model)", "reconciliationBlock(", "moneyBlock(model)", "capacityBlock(model)", "sealedSummary"] {
        s127Expect(about.contains(kept), "About these numbers keeps \(kept) — a cleanup never deletes a capability")
    }
    s127Expect(view.contains("format(\"Measured: %@\", VisualizerLocalization.argument(totals.qualityLabel))"), "per-row accuracy moved into the row tooltip")

    // s127 picker fix: natural width, never a fixed one.
    // Theme kit adoption: both are the kit's segmented picker (native
    // segmented control in Standard, pixel segments in Retro).
    s127Expect(view.components(separatedBy: "ThemedSegmentedPicker(").count == 3,
               "the grain and billing pickers are both segmented")
    let pickers = view.components(separatedBy: "ThemedSegmentedPicker(").dropFirst()
    for picker in pickers {
        let tail = String(picker.prefix(420))
        s127Expect(tail.contains(".fixedSize()") && !tail.contains(".frame(width:"),
                   "a segmented picker sizes itself (.fixedSize), never a fixed width that rubber-bands")
    }

    // Color channels: the billing palette owns no status hue.
    let palette = view.components(separatedBy: "enum UsageBillingPalette").dropFirst().first?
        .components(separatedBy: "\n}\n").first ?? ""
    s127Expect(!palette.isEmpty, "the billing-class palette is one named place")
    for statusHue in [".blue", ".cyan", ".green", ".mint", ".yellow", ".orange", ".red", ".teal", ".indigo",
                      ".brown", ".pink", "accomplishedGold"] {
        s127Expect(!palette.contains("Color\(statusHue)") && !palette.contains("= \(statusHue)"),
                   "the billing palette never borrows the channel hue \(statusHue)")
    }
    s127Expect(view.contains("UsageReportDashboard.costSeverity("), "row cost color comes from the tested severity bands")

    // Retro skin hooks, no conditional content around the theme.
    s127Expect(view.contains(".themedText(.heading, standard: .panelTitle)") && view.contains(".retroMeterFill(glow:"),
               "the section wears the Retro skin through the shared hooks")
    s127Expect(!view.contains("theme.isRetro") && !view.contains("if theme =="),
               "Standard stays pixel-identical: no theme branch around content")

    // Enrichment is optional and read off main; the session directory never
    // becomes observed state or export data.
    s127Expect(coordinator.contains("try? detailSource.read(") && coordinator.contains("includeBreakdowns: false"),
               "the detail and previous-period reads are enrichments that cannot fail the report")
    s127Expect(scanner.contains("@ObservationIgnored private(set) var usageSessionDirectory")
               && scanner.contains("usageSessionDirectoryLimit"),
               "the session directory is bounded and never drives a re-render")
    s127Expect(!exporter.contains("usageSessionDirectory") && !exporter.contains("SessionDirectoryEntry"),
               "session titles never reach the exported state")
    s127Expect(detail.contains("sessionDirectory: Array(scanner.usageSessionDirectory.values)")
               && detail.contains("details: usageReports.details"),
               "the dashboard hands the enrichment to the view and the directory to the load")
}
