import Foundation
import SQLite3
import ClaudeVisualizerCore

// s127: billing classification by route, API-price equivalents, the pinned
// local installation, and the one-time Hermes/OpenCode history rebuild.
// Synthetic fixtures in temporary directories only; no real ledger or source
// database is touched.

private func s127Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s127Scratch(_ label: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("s127-\(label)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func s127SQL(_ path: String, _ statements: [String]) {
    var handle: OpaquePointer?
    guard sqlite3_open(path, &handle) == SQLITE_OK, let db = handle else {
        s127Expect(false, "could not open fixture \(path)")
        return
    }
    defer { sqlite3_close(db) }
    for statement in statements {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, statement, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "?"
            sqlite3_free(error)
            s127Expect(false, "fixture SQL failed: \(message) in \(statement)")
        }
    }
}

private func s127Ms(_ day: String, _ hour: Int, _ minute: Int = 0) -> Int64 {
    let start = AccountingCalendar.date(fromDayKey: day)!
    return Int64((start.timeIntervalSince1970 * 1000).rounded()) + Int64(hour * 3_600_000 + minute * 60_000)
}

private func s127Seconds(_ ms: Int64) -> String { String(Double(ms) / 1000) }

private func s127Store(_ directory: URL) -> (store: UsageLedgerStore, path: String) {
    let path = directory.appendingPathComponent("usage-ledger.db").path
    do {
        return (try UsageLedgerStore(path: path), path)
    } catch {
        s127Expect(false, "could not open the ledger: \(error)")
        exit(1)
    }
}

// MARK: - Route rules

func testS127RouteRulesClassifyEveryObservedRoute() {
    typealias Case = (provider: String, base: String, mode: String, billing: BillingClass, id: String)
    let cases: [Case] = [
        ("openai-codex", "https://chatgpt.com/backend-api/codex", "subscription_included", .subscriptionIncluded, "openai-codex"),
        ("openai-codex", "https://chatgpt.com/backend-api/codex/", "", .subscriptionIncluded, "openai-codex"),
        ("auto", "https://chatgpt.com/backend-api/codex/", "", .subscriptionIncluded, "openai-codex"),
        ("main", "https://chatgpt.com/backend-api/codex/", "", .subscriptionIncluded, "openai-codex"),
        ("deepseek", "https://api.deepseek.com/v1", "", .meteredAPI, "deepseek"),
        // Hermes mislabels these two; the route decides.
        ("deepseek", "https://api.deepseek.com/v1/", "subscription_included", .meteredAPI, "deepseek"),
        ("openrouter", "https://openrouter.ai/api/v1/", "subscription_included", .meteredAPI, "openrouter"),
        ("main", "https://api.deepseek.com/v1/", "", .meteredAPI, "deepseek"),
        ("custom", "https://inference-api.nousresearch.com/v1", "", .meteredAPI, "nous-portal"),
        ("openrouter", "https://openrouter.ai/api/v1", "", .meteredAPI, "openrouter"),
        ("xai", "https://api.x.ai/v1", "", .meteredAPI, "xai"),
        ("zai", "https://api.z.ai/api/coding/paas/v4", "", .subscriptionIncluded, "zai-coding-plan"),
        ("zai", "https://api.z.ai/api/paas/v4", "", .meteredAPI, "zai"),
        ("kimi-coding", "https://api.kimi.com/coding/v1/", "", .subscriptionIncluded, "kimi-code-plan-global"),
        ("kimi-coding", "https://api.kimi.com/coding", "subscription_included", .subscriptionIncluded, "kimi-code-plan-global"),
        ("kimi", "https://api.moonshot.ai/v1", "", .meteredAPI, "moonshot"),
        ("anthropic", "https://api.anthropic.com", "", .subscriptionIncluded, "anthropic"),
        ("auto", "https://api.anthropic.com", "", .subscriptionIncluded, "anthropic"),
        ("claude-subscription-directsdk-experimental", "claude-subscription-directsdk-experimental", "",
         .subscriptionIncluded, "anthropic"),
        ("claude-subscription-directsdk-experimental", "http://claude-subscription-directsdk-experimental", "",
         .subscriptionIncluded, "anthropic"),
        ("lab-node", "http://100.64.0.42:8888/v1/", "", .localSelfHosted, "lab-node"),
        ("lab-node", "http://100.64.0.42:8000/v1", "subscription_included", .localSelfHosted, "lab-node"),
        ("custom", "http://100.64.0.42:8000/v1", "", .localSelfHosted, "self-hosted"),
        ("lab-node-local", "http://peer.local:8000/v1", "", .localSelfHosted, "lab-node"),
        ("custom", "http://peer.local:8000/v1", "", .localSelfHosted, "self-hosted"),
        ("custom", "http://peer-example:8000/v1", "", .localSelfHosted, "self-hosted"),
        ("openai-api", "http://100.64.0.42:8000/v1/", "", .localSelfHosted, "self-hosted"),
        ("auto", "http://peer.local:8000/v1/", "", .localSelfHosted, "self-hosted"),
        ("main", "http://100.64.0.42:8000/v1/", "", .localSelfHosted, "self-hosted"),
        ("custom", "http://192.168.1.20:11434/v1", "", .localSelfHosted, "self-hosted"),
        ("", "", "", .unknown, "unknown"),
        ("auto", "", "", .unknown, "unknown"),
        // OpenCode routes carry a provider id and no endpoint.
        ("zai-coding-plan", "", "", .subscriptionIncluded, "zai-coding-plan"),
        ("kimi-code-plan-global", "", "", .subscriptionIncluded, "kimi-code-plan-global"),
        ("deepseek", "", "", .meteredAPI, "deepseek"),
        ("anthropic", "", "", .subscriptionIncluded, "anthropic"),
    ]
    for item in cases {
        let route = UsageBillingRouteRules.route(provider: item.provider, baseURL: item.base, billingMode: item.mode)
        s127Expect(
            route.billingClass == item.billing && route.providerID == item.id,
            "route \(item.provider)|\(item.base)|\(item.mode) → \(route.billingClass)/\(route.providerID), expected \(item.billing)/\(item.id)"
        )
        s127Expect(!route.providerID.contains("/") && !route.providerID.contains(":"),
                   "a stored route id never carries a URL (\(route.providerID))")
    }
    // Userinfo and a query are never read into anything stored.
    let secret = UsageBillingRouteRules.route(
        provider: "custom", baseURL: "https://user:pa55@api.deepseek.com/v1?key=abc"
    )
    s127Expect(secret.billingClass == .meteredAPI && secret.providerID == "deepseek",
               "credentials in a base URL never reach the route (\(secret.providerID))")
    s127Expect(UsageBillingRouteRules.displayName(providerID: "lab-node") == "Lab node (local)"
               && UsageBillingRouteRules.displayName(providerID: "nous-portal") == "Nous Portal",
               "route ids have readable names")
}

// MARK: - API-price equivalents

func testS127APIEquivalentPricesMirrorTheRegistryAndNeverFallBack() {
    let snapshot = PricingProvenance.current
    for (lane, entries) in Dictionary(grouping: ModelPricingRegistry.apiEquivalentEntries, by: \.lane) {
        let rows = snapshot.entries(provider: lane)
        s127Expect(rows.count == entries.reduce(0) { $0 + $1.modelMatchers.count },
                   "the \(lane) lane materializes one row per matcher")
        for (ordinal, entry) in entries.enumerated() {
            let entryRows = rows.filter { $0.entryID == entry.entryID }
            s127Expect(entryRows.map(\.modelMatcher) == entry.modelMatchers, "\(entry.entryID) keeps its matchers in order")
            for row in entryRows {
                func micro(_ value: Double) -> Int64 { Int64((value * 1_000_000).rounded()) }
                s127Expect(row.entryOrdinal == ordinal, "\(entry.entryID) ordinal is dense per lane")
                s127Expect(row.inputRate.microUSDPerMillionTokens == micro(entry.inputPerMTok), "\(entry.entryID) input")
                s127Expect(row.outputRate.microUSDPerMillionTokens == micro(entry.outputPerMTok), "\(entry.entryID) output")
                s127Expect(row.cacheReadRate?.microUSDPerMillionTokens == micro(entry.cacheReadPerMTok), "\(entry.entryID) cache read")
                s127Expect(row.cacheWriteRate?.microUSDPerMillionTokens == micro(entry.cacheWritePerMTok), "\(entry.entryID) cache write")
                s127Expect(row.sourceURL == entry.sourceURL && row.verifiedDate == entry.lastVerifiedDate,
                           "\(entry.entryID) carries its official source and verification date")
            }
        }
        s127Expect(!rows.contains { $0.entryID == PricingProvenance.fallbackEntryID(provider: lane) },
                   "the \(lane) lane has no catch-all")
    }
    let resolutions: [(lane: String, model: String, entry: String?)] = [
        ("zai", "glm-5.3", "zai.glm-5.3"),
        ("zai", "LibertAIDAI/GLM-5.3-Flash-NVFP4", "zai.glm-5.3-flash"),
        ("zai", "z-ai/glm-5.3-flash", "zai.glm-5.3-flash"),
        ("moonshot", "k3", "moonshot.kimi-k3"),
        ("moonshot", "k3-256k", "moonshot.kimi-k3"),
        ("moonshot", "kimi-k3", "moonshot.kimi-k3"),
        ("deepseek", "deepseek-v4-flash-0731", "deepseek.flash"),
        ("deepseek", "deepseek-flash", "deepseek.flash"),
        ("deepseek", "deepseek-v4-pro", "deepseek.v4-pro"),
        ("deepseek", "deepseek", nil),
    ]
    for item in resolutions {
        s127Expect(snapshot.entry(provider: item.lane, model: item.model)?.entryID == item.entry,
                   "\(item.model) resolves to \(item.entry ?? "nothing") in \(item.lane)")
    }
    // The display cost paths never see these entries.
    s127Expect(!ModelPricingRegistry.codexEntries.contains { $0.modelMatchers.contains("glm-5.3") }
               && !ModelPricingRegistry.claudeEntries.contains { $0.modelMatchers.contains("k3") },
               "API-price equivalents stay out of the display registry")

    // Money semantics per class.
    let counts = UsageLedgerCounts(totalTokens: 2_200, inputTokens: 2_000, cacheReadTokens: 0,
                                   cacheWriteTokens: 0, outputTokens: 200)
    let local = UsageBillingRouteRules.route(provider: "custom", baseURL: "http://100.64.0.42:8000/v1")
    let glm = UsageRouteMoney.estimate(route: local, model: "LibertAIDAI/GLM-5.3-Flash-NVFP4", counts: counts)
    s127Expect(glm?.kind == .subscriptionAPIEquivalent && glm?.amount.value == 400,
               "local GLM is priced at the GLM API price as an equivalent (\(glm?.amount.value ?? -1))")
    s127Expect(UsageRouteMoney.estimate(route: local, model: "lab-node", counts: counts) == nil,
               "an unrecognized local model stays unpriced")
    s127Expect(UsageRouteMoney.estimate(route: local, model: "gpt-oss-120b", counts: counts) == nil,
               "a local model never borrows a lane's catch-all rate")
    let metered = UsageBillingRouteRules.route(provider: "deepseek", baseURL: "https://api.deepseek.com/v1")
    s127Expect(UsageRouteMoney.estimate(route: metered, model: "deepseek-flash", counts: counts)?.kind == .estimatedAPI,
               "a metered route's list-price estimate is API spend")
    s127Expect(UsageRouteMoney.reportedKind(billingClass: .meteredAPI, sourceKind: .sourceReportedUnknown) == .estimatedAPI
               && UsageRouteMoney.reportedKind(billingClass: .subscriptionIncluded, sourceKind: .estimatedAPI) == .subscriptionAPIEquivalent
               && UsageRouteMoney.reportedKind(billingClass: .localSelfHosted, sourceKind: .estimatedAPI) == .subscriptionAPIEquivalent
               && UsageRouteMoney.reportedKind(billingClass: .unknown, sourceKind: .sourceReportedUnknown) == .sourceReportedUnknown,
               "a reported amount takes its route's kind; an unknown route keeps the source's")
    let combined = UsageRouteMoney.combine(
        source: [UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: try! MicroUSD(10))],
        estimate: UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: try! MicroUSD(99))
    )
    s127Expect(combined.money.count == 1 && combined.money.first?.amount.value == 10 && !combined.estimateApplied,
               "the source's own amount wins its kind")
}

// MARK: - Pinned local installation

func testS127LocalInstallationIsPinnedAcrossHostNameChanges() {
    let directory = s127Scratch("installation")
    defer { try? FileManager.default.removeItem(at: directory) }
    let (store, _) = s127Store(directory)
    defer { store.close() }
    do {
        let first = try store.adoptLocalInstallation(proposedInstallationID: "inst-stable", machineID: "m-a", createdAtMs: 1_000)
        s127Expect(first == "inst-stable", "a new ledger registers the proposed installation")
        let renamed = try store.adoptLocalInstallation(proposedInstallationID: "inst-other", machineID: "m-b", createdAtMs: 2_000)
        s127Expect(renamed == "inst-stable", "a later proposal never registers a second installation (\(renamed))")
        let ids = try store.installationIDs()
        s127Expect(ids == ["inst-stable"], "one installation row (\(ids))")
        let pinned = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey)
        s127Expect(pinned == "inst-stable", "the choice is pinned in ledger_metadata")
    } catch {
        s127Expect(false, "installation pinning threw \(error)")
    }

    // The machine id is a digest of the platform UUID: stable, and it never
    // carries the UUID itself.
    let digest = UsageLedgerMachineIdentity.machineID(platformUUID: "ABCDEF01-2345-6789-ABCD-EF0123456789")
    s127Expect(digest.hasPrefix("mac-") && digest.count == 36 && !digest.lowercased().contains("abcdef01"),
               "the machine id is a bounded digest (\(digest))")
    s127Expect(digest == UsageLedgerMachineIdentity.machineID(platformUUID: "abcdef01-2345-6789-abcd-ef0123456789 "),
               "and it does not depend on the UUID's spelling")
    let live = UsageLedgerMachineIdentity.stableMachineID(hostNameFallback: "host-a.local")
    s127Expect(live == UsageLedgerMachineIdentity.stableMachineID(hostNameFallback: "host-b.local"),
               "this Mac's id does not follow the host name")
}

// MARK: - Spreading

func testS127HistorySpreadIsExactAndFollowsActivity() {
    for (amount, weights) in [(Int64(10), [Int64(1), 1, 1]), (7, [3, 0, 1]), (1_000_000_007, [5, 9, 2, 13]), (5, [0, 0])] {
        let parts = HermesLedgerHistorySpread.apportion(amount, weights: weights)
        s127Expect(parts.reduce(0, +) == amount, "apportioning \(amount) over \(weights) is exact (\(parts))")
        s127Expect(parts.allSatisfy { $0 >= 0 }, "no part is negative")
    }
    s127Expect(HermesLedgerHistorySpread.apportion(7, weights: [3, 0, 1])[1] == 0, "a zero weight gets nothing")

    let start = s127Ms("2026-08-10", 22)
    let end = s127Ms("2026-08-11", 2)
    let hour = start / 3_600_000
    let byActivity = HermesLedgerHistorySpread.dayWeights(
        startMs: start, endMs: end, activity: [hour: 1, hour + 3: 3]
    )
    s127Expect(byActivity.map(\.dayKey) == ["2026-08-10", "2026-08-11"] && byActivity.map(\.weight) == [1, 3],
               "message activity per hour weights the days (\(byActivity))")
    let uniform = HermesLedgerHistorySpread.dayWeights(startMs: start, endMs: end, activity: nil)
    s127Expect(uniform.count == 2 && uniform[0].weight == uniform[1].weight,
               "without activity the window's time decides: two hours each side (\(uniform))")
    let instant = HermesLedgerHistorySpread.dayWeights(startMs: start, endMs: start, activity: nil)
    s127Expect(instant.map(\.dayKey) == ["2026-08-10"], "a zero-length window is one day")
    for weight in byActivity + uniform {
        s127Expect(AccountingCalendar.dayKey(forMs: weight.instantMs) == weight.dayKey,
                   "each day's instant lies inside that day")
    }
    // DST: 2026-11-01 is a 25-hour New York day and still one day.
    let dst = HermesLedgerHistorySpread.dayWeights(
        startMs: s127Ms("2026-11-01", 0), endMs: s127Ms("2026-11-02", 0) - 1, activity: nil
    )
    s127Expect(dst.map(\.dayKey) == ["2026-11-01"], "a 25-hour day is one day (\(dst.map(\.dayKey)))")
}

// MARK: - Hermes fixture

private let s127HermesDDL = [
    """
    CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT NOT NULL DEFAULT 'cli', parent_session_id TEXT,
      started_at REAL NOT NULL, archived INTEGER NOT NULL DEFAULT 0, billing_provider TEXT, billing_base_url TEXT,
      billing_mode TEXT, api_call_count INTEGER DEFAULT 0, tool_call_count INTEGER DEFAULT 0,
      input_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0,
      cache_write_tokens INTEGER DEFAULT 0, reasoning_tokens INTEGER DEFAULT 0, estimated_cost_usd REAL,
      actual_cost_usd REAL, cost_status TEXT, cost_source TEXT, title TEXT);
    """,
    """
    CREATE TABLE session_model_usage (session_id TEXT NOT NULL, model TEXT NOT NULL,
      billing_provider TEXT NOT NULL DEFAULT '', billing_base_url TEXT NOT NULL DEFAULT '',
      billing_mode TEXT NOT NULL DEFAULT '', task TEXT NOT NULL DEFAULT '',
      api_call_count INTEGER NOT NULL DEFAULT 0, input_tokens INTEGER NOT NULL DEFAULT 0,
      output_tokens INTEGER NOT NULL DEFAULT 0, cache_read_tokens INTEGER NOT NULL DEFAULT 0,
      cache_write_tokens INTEGER NOT NULL DEFAULT 0, reasoning_tokens INTEGER NOT NULL DEFAULT 0,
      estimated_cost_usd REAL NOT NULL DEFAULT 0, actual_cost_usd REAL NOT NULL DEFAULT 0,
      cost_status TEXT, cost_source TEXT, first_seen REAL, last_seen REAL,
      PRIMARY KEY (session_id, model, billing_provider, billing_base_url, billing_mode, task));
    """,
    """
    CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL,
      content TEXT, timestamp REAL NOT NULL);
    """,
    "CREATE INDEX idx_messages_session ON messages(session_id, timestamp);",
]

private func s127Session(_ id: String, started: Int64, archived: Bool = false) -> String {
    "INSERT INTO sessions (id, started_at, archived) VALUES ('\(id)', \(s127Seconds(started)), \(archived ? 1 : 0));"
}

private func s127ModelRow(
    session: String, model: String, provider: String, base: String, mode: String = "",
    input: Int, output: Int, cacheRead: Int = 0, calls: Int = 1,
    cost: Double = 0, status: String = "unknown", source: String = "none",
    first: Int64, last: Int64
) -> String {
    """
    INSERT OR REPLACE INTO session_model_usage (session_id, model, billing_provider, billing_base_url, billing_mode,
      task, api_call_count, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens,
      estimated_cost_usd, actual_cost_usd, cost_status, cost_source, first_seen, last_seen)
    VALUES ('\(session)', '\(model)', '\(provider)', '\(base)', '\(mode)', '', \(calls), \(input), \(output),
      \(cacheRead), 0, 0, \(cost), 0, '\(status)', '\(source)', \(s127Seconds(first)), \(s127Seconds(last)));
    """
}

private func s127Message(_ session: String, _ at: Int64) -> String {
    "INSERT INTO messages (session_id, role, content, timestamp) VALUES ('\(session)', 'assistant', 'x', \(s127Seconds(at)));"
}

private func s127HermesTokens(_ store: UsageLedgerStore, installation: String? = nil) -> Int64 {
    let facts = (try? store.dayFacts(
        measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: "hermes-"
    )) ?? []
    return facts.filter { installation == nil || $0.installationID == installation }
        .reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }
}

func testS127HermesHistoryRebuildFillsPreLedgerUsageWithoutDoubleCounting() {
    let d0 = "2026-08-10"
    let d1 = "2026-08-11"
    let directory = s127Scratch("hermes-history")
    defer { try? FileManager.default.removeItem(at: directory) }
    let hermesRoot = directory.appendingPathComponent("hermes", isDirectory: true)
    let alphaDir = hermesRoot.appendingPathComponent("profiles/alpha", isDirectory: true)
    let betaDir = hermesRoot.appendingPathComponent("profiles/beta", isDirectory: true)
    try? FileManager.default.createDirectory(at: alphaDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: betaDir, withIntermediateDirectories: true)
    let alpha = alphaDir.appendingPathComponent("state.db").path
    let beta = betaDir.appendingPathComponent("state.db").path
    let codex = "https://chatgpt.com/backend-api/codex"

    // v1: the session's cumulative row before the ledger ever saw it.
    s127SQL(alpha, s127HermesDDL + [
        s127Session("s1", started: s127Ms(d0, 9)),
        s127ModelRow(session: "s1", model: "gpt-5.6-sol", provider: "openai-codex", base: codex,
                     mode: "subscription_included", input: 1_000, output: 100, cacheRead: 5_000,
                     first: s127Ms(d0, 9), last: s127Ms(d0, 20)),
        s127Message("s1", s127Ms(d0, 9, 5)), s127Message("s1", s127Ms(d0, 9, 20)),
        s127Message("s1", s127Ms(d0, 9, 40)), s127Message("s1", s127Ms(d1, 10, 15)),
    ])
    let archivedDeepSeek = s127ModelRow(
        session: "s2", model: "deepseek-flash", provider: "deepseek", base: "https://api.deepseek.com/v1",
        mode: "subscription_included", input: 300, output: 30, cost: 0.01, status: "estimated",
        source: "official_docs_snapshot", first: s127Ms(d0, 10), last: s127Ms(d0, 10, 30)
    )
    // beta is a clone that carries the same archived row: it must count once.
    s127SQL(beta, s127HermesDDL + [s127Session("s2", started: s127Ms(d0, 10), archived: true), archivedDeepSeek])

    let (store, _) = s127Store(directory)
    defer { store.close() }
    do {
        // Two installations for ONE Mac (the host-name drift): the live lane
        // wrote under the newer one.
        try store.registerInstallation(installationID: "inst-a", machineID: "m-a", createdAtMs: 1_000)
        try store.registerInstallation(installationID: "inst-b", machineID: "m-b", createdAtMs: 2_000)
        func liveTick(at ms: Int64) throws {
            let sweep = HermesLedgerSourceReader.sweep(databasePath: alpha, profileID: "alpha", observedAtMs: ms)
            s127Expect(sweep.origin == .fresh, "the fixture sweeps fresh (\(sweep.warnings))")
            _ = try HermesLedgerIngestionRound.commit(sweeps: [sweep], installationID: "inst-b", store: store)
        }
        try liveTick(at: s127Ms(d1, 10))  // baseline: nothing published
        s127SQL(alpha, [s127ModelRow(session: "s1", model: "gpt-5.6-sol", provider: "openai-codex", base: codex,
                                     mode: "subscription_included", input: 1_400, output: 150, cacheRead: 6_000,
                                     first: s127Ms(d0, 9), last: s127Ms(d1, 10, 30))])
        try liveTick(at: s127Ms(d1, 11))  // one live day fact
        s127Expect(s127HermesTokens(store) == 400 + 50 + 1_000, "the live lane measured only the delta")

        // v3: growth after the last live tick, the archived clone, and a Lab node row.
        s127SQL(alpha, [
            s127ModelRow(session: "s1", model: "gpt-5.6-sol", provider: "openai-codex", base: codex,
                         mode: "subscription_included", input: 1_500, output: 160, cacheRead: 6_100,
                         first: s127Ms(d0, 9), last: s127Ms(d1, 12)),
            s127Session("s2", started: s127Ms(d0, 10), archived: true), archivedDeepSeek,
            s127Session("s3", started: s127Ms(d1, 9)),
            s127ModelRow(session: "s3", model: "LibertAIDAI/GLM-5.3-Flash-NVFP4", provider: "lab-node",
                         base: "http://100.64.0.42:8000/v1", input: 2_000, output: 200,
                         first: s127Ms(d1, 9), last: s127Ms(d1, 9, 10)),
        ])
        // A legacy fact of a profile that no longer exists: kept, reclassified.
        let legacy = UsageLedgerFact(
            installationID: "inst-b", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
            sourceEventID: "hermes-day-v1:gone-profile-probe", sourceRevision: 0, harness: .hermes,
            profileID: "gone", childSessionID: "s9", provider: "deepseek", model: "deepseek-flash",
            billingClass: .unknown, quality: .reconstructed, periodGrain: .day, dayKey: d0,
            counts: UsageLedgerCounts(totalTokens: 50, inputTokens: 50),
            money: [UsageLedgerMoneyAmount(kind: .sourceReportedUnknown, amount: try MicroUSD(7))],
            sourceAtMs: s127Ms(d0, 12), observedAtMs: s127Ms(d0, 12)
        )
        _ = try store.apply(facts: [legacy])

        let now = s127Ms(d1, 13)
        let profiles = UsageLedgerHistoryRebuild.discoverHermesProfiles(hermesRoot: hermesRoot)
        s127Expect(profiles.map(\.profileID) == ["alpha", "beta"], "both profiles are discovered")
        let outcome = try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: profiles, openCodeDatabasePath: nil,
            proposedInstallationID: "inst-new", machineID: "m-new", nowMs: now
        )
        s127Expect(outcome.completed && outcome.localInstallationID == "inst-new" && outcome.hermesProfilesFailed.isEmpty,
                   "the rebuild completes under the stable installation (\(outcome))")

        let sourceTotal: Int64 = (1_500 + 160 + 6_100) + (300 + 30) + (2_000 + 200)
        s127Expect(s127HermesTokens(store) == sourceTotal + 50,
                   "every source token is in the ledger exactly once (\(s127HermesTokens(store)) vs \(sourceTotal + 50))")
        let facts = try store.dayFacts(measurementSources: HermesLedgerMeasurementSource.all, eventIDPrefix: "hermes-")
        s127Expect(facts.allSatisfy { $0.installationID == "inst-new" },
                   "every fact of the host-name installations was folded into the stable one")
        let s1 = facts.filter { $0.childSessionID == "s1" }
        let live = s1.first { $0.sourceEventID.hasPrefix(HermesLedgerHistoryPlanner.liveEventPrefix) }
        s127Expect(live?.installationID == "inst-new" && live?.dayKey == d1 && live?.counts.totalTokens == 1_450,
                   "the exact live day fact keeps its day and amount")
        s127Expect(live?.billingClass == .subscriptionIncluded && live?.provider == "openai-codex"
                   && live?.money.map(\.kind) == [.subscriptionAPIEquivalent] && live?.pricingSnapshotID != nil,
                   "and is reclassified with an API-price equivalent (\(String(describing: live?.money)))")
        let s1History = s1.filter { $0.sourceEventID.hasPrefix(HermesLedgerHistoryPlanner.historyEventPrefix) }
        let d0History = s1History.first { $0.dayKey == d0 }
        s127Expect(d0History?.counts.inputTokens == 750 && d0History?.counts.cacheReadTokens == 3_750,
                   "pre-ledger usage follows the session's activity: 3 of 4 messages on d0 (\(String(describing: d0History?.counts)))")
        s127Expect(s1History.allSatisfy { $0.quality == .estimated }, "a spread across days is estimated")
        let s1Total = s1.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }
        s127Expect(s1Total == 1_500 + 160 + 6_100, "the session's days add up to its cumulative row (\(s1Total))")

        let s2 = facts.filter { $0.childSessionID == "s2" }
        s127Expect(s2.reduce(0) { $0 + ($1.counts.totalTokens ?? 0) } == 330,
                   "a row cloned into two profiles counts once")
        s127Expect(s2.allSatisfy { $0.billingClass == .meteredAPI && $0.provider == "deepseek" }
                   && s2.flatMap(\.money).map(\.kind) == [.estimatedAPI]
                   && s2.flatMap(\.money).first?.amount.value == 10_000,
                   "DeepSeek is metered API whatever Hermes' label; its own estimate is API spend")
        let s3 = facts.filter { $0.childSessionID == "s3" }
        s127Expect(s3.count == 1 && s3.first?.billingClass == .localSelfHosted && s3.first?.provider == "lab-node"
                   && s3.first?.quality == .reconstructed,
                   "Lab node usage is local and lands on its one day")
        s127Expect(s3.first?.money.first?.kind == .subscriptionAPIEquivalent && s3.first?.money.first?.amount.value == 400,
                   "and is priced at the GLM API price as an equivalent")
        let gone = facts.first { $0.profileID == "gone" }
        s127Expect(gone?.billingClass == .meteredAPI && gone?.money.map(\.kind) == [.estimatedAPI]
                   && gone?.counts.totalTokens == 50,
                   "a fact whose profile is gone keeps its numbers and takes the route's class")

        // Handoff: a live round right after the rebuild measures nothing new.
        let after = HermesLedgerSourceReader.sweep(databasePath: alpha, profileID: "alpha", observedAtMs: now + 60_000)
        let round = try HermesLedgerIngestionRound.commit(sweeps: [after], installationID: "inst-new", store: store)
        s127Expect(round.receipts.allSatisfy { $0.plan.facts.isEmpty }, "the live lane continues from the rebuilt baseline")
        // Growth after the rebuild is a same-day live delta, counted once.
        s127SQL(alpha, [s127ModelRow(session: "s1", model: "gpt-5.6-sol", provider: "openai-codex", base: codex,
                                     mode: "subscription_included", input: 1_600, output: 160, cacheRead: 6_100,
                                     first: s127Ms(d0, 9), last: s127Ms(d1, 14))])
        let grown = HermesLedgerSourceReader.sweep(databasePath: alpha, profileID: "alpha", observedAtMs: now + 120_000)
        _ = try HermesLedgerIngestionRound.commit(sweeps: [grown], installationID: "inst-new", store: store)
        s127Expect(s127HermesTokens(store) == sourceTotal + 50 + 100, "later growth is added exactly once")

        // Idempotent: a second run is a no-op, and a run interrupted before
        // its markers landed re-derives the same totals.
        let again = try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: profiles, openCodeDatabasePath: nil,
            proposedInstallationID: "inst-new", machineID: "m-new", nowMs: now + 180_000
        )
        s127Expect(again.alreadyComplete, "the rebuild runs once")
        let alphaMarker = "history_rebuild.hermes." + HermesLedgerCursorKey.profileNamespace(profileID: "alpha")
        try store.commitRebuild(UsageLedgerRebuildBatch(metadata: [(alphaMarker, "interrupted")]))
        let resumed = try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: profiles, openCodeDatabasePath: nil,
            proposedInstallationID: "inst-new", machineID: "m-new", nowMs: now + 240_000
        )
        s127Expect(resumed.hermesProfilesRebuilt == ["alpha"], "only the unstamped profile is redone")
        s127Expect(s127HermesTokens(store) == sourceTotal + 50 + 100,
                   "a redone profile never double counts (\(s127HermesTokens(store)))")
    } catch {
        s127Expect(false, "the Hermes history rebuild threw \(error)")
    }
}

// MARK: - OpenCode

private let s127OpenCodeDDL = [
    "CREATE TABLE session (id text PRIMARY KEY, parent_id text, model text, time_created integer NOT NULL, time_updated integer NOT NULL, time_archived integer);",
    "CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);",
    "CREATE INDEX message_session_time_created_id_idx ON message (session_id, time_created, id);",
]

private func s127OpenCodeMessage(_ id: String, session: String, provider: String, model: String,
                                 cost: Double, input: Int, output: Int, at: Int64) -> String {
    let data = "{\"id\":\"\(id)\",\"role\":\"assistant\",\"providerID\":\"\(provider)\",\"modelID\":\"\(model)\","
        + "\"cost\":\(cost),\"tokens\":{\"input\":\(input),\"output\":\(output),\"reasoning\":0,\"cache\":{\"read\":0,\"write\":0}}}"
    return "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES ('\(id)', '\(session)', \(at), \(at), '\(data)');"
}

func testS127OpenCodeRebuildRemovesInstallationDuplicatesAndPricesSubscriptions() {
    let d0 = "2026-08-10"
    let d1 = "2026-08-11"
    let directory = s127Scratch("opencode-history")
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("opencode.db").path
    s127SQL(source, s127OpenCodeDDL + [
        "INSERT INTO session (id, time_created, time_updated) VALUES ('ses_a', \(s127Ms(d0, 8)), \(s127Ms(d1, 9)));",
        s127OpenCodeMessage("m1", session: "ses_a", provider: "zai-coding-plan", model: "glm-5.3",
                            cost: 0, input: 1_000, output: 100, at: s127Ms(d0, 9)),
        s127OpenCodeMessage("m2", session: "ses_a", provider: "zai-coding-plan", model: "glm-5.3",
                            cost: 0, input: 2_000, output: 200, at: s127Ms(d1, 9)),
        s127OpenCodeMessage("m3", session: "ses_a", provider: "deepseek", model: "deepseek-flash",
                            cost: 0.02, input: 500, output: 50, at: s127Ms(d1, 10)),
    ])
    let (store, _) = s127Store(directory)
    defer { store.close() }
    do {
        try store.registerInstallation(installationID: "inst-a", machineID: "m-a", createdAtMs: 1_000)
        try store.registerInstallation(installationID: "inst-b", machineID: "m-b", createdAtMs: 2_000)
        // The drift bug: the same window ingested under two installations.
        for installation in ["inst-a", "inst-b"] {
            let sweep = OpenCodeLedgerIngestion.sweep(databasePath: source, fromDayKey: d0, throughDayKey: d1,
                                                      observedAtMs: s127Ms(d1, 12))
            _ = try OpenCodeLedgerIngestion.ingest(sweep: sweep, installationID: installation, store: store)
        }
        let before = try store.dayFacts(measurementSources: OpenCodeLedgerMeasurementSource.all, eventIDPrefix: "ocmsg-")
        s127Expect(before.count == 6, "the fixture reproduces the triple-count shape (\(before.count))")

        let outcome = try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: [], openCodeDatabasePath: source,
            proposedInstallationID: "inst-new", machineID: "m-new", nowMs: s127Ms(d1, 13)
        )
        s127Expect(outcome.completed && outcome.openCodeWindowsFailed == 0, "the OpenCode rebuild completes (\(outcome))")
        let after = try store.dayFacts(measurementSources: OpenCodeLedgerMeasurementSource.all, eventIDPrefix: "ocmsg-")
        s127Expect(after.count == 3 && after.allSatisfy { $0.installationID == "inst-new" },
                   "each message is one fact, under the pinned installation (\(after.count))")
        s127Expect(after.reduce(0) { $0 + ($1.counts.totalTokens ?? 0) } == 1_100 + 2_200 + 550,
                   "no message is counted twice")
        let glm = after.filter { $0.provider == "zai-coding-plan" }
        let d0GLM = glm.first { $0.dayKey == d0 }
        s127Expect(glm.allSatisfy { $0.billingClass == .subscriptionIncluded } && d0GLM?.money.first?.kind == .subscriptionAPIEquivalent
                   && d0GLM?.money.first?.amount.value == 1_840,
                   "coding-plan GLM carries its GLM API-price equivalent (\(String(describing: d0GLM?.money)))")
        let deepseek = after.first { $0.provider == "deepseek" }
        s127Expect(deepseek?.billingClass == .meteredAPI && deepseek?.money.map(\.kind) == [.estimatedAPI]
                   && deepseek?.money.first?.amount.value == 20_000,
                   "DeepSeek's reported cost is API spend")
        let again = try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: [], openCodeDatabasePath: source,
            proposedInstallationID: "inst-new", machineID: "m-new", nowMs: s127Ms(d1, 14)
        )
        s127Expect(again.alreadyComplete, "and it runs once")
    } catch {
        s127Expect(false, "the OpenCode rebuild threw \(error)")
    }
}

// MARK: - Live lane classification

func testS127LiveHermesLaneUsesTheRouteRule() {
    let day = "2026-08-12"
    let directory = s127Scratch("live-route")
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("state.db").path
    s127SQL(path, s127HermesDDL + [
        s127Session("n1", started: s127Ms(day, 9)),
        s127ModelRow(session: "n1", model: "z-ai/glm-5.3-flash", provider: "custom",
                     base: "https://inference-api.nousresearch.com/v1", input: 10, output: 1,
                     cost: 0.001, status: "estimated", source: "provider_models_api",
                     first: s127Ms(day, 9), last: s127Ms(day, 9)),
    ])
    let (store, _) = s127Store(directory)
    defer { store.close() }
    do {
        try store.registerInstallation(installationID: "inst", machineID: "m", createdAtMs: 1)
        let first = HermesLedgerSourceReader.sweep(databasePath: path, profileID: "p", observedAtMs: s127Ms(day, 10))
        _ = try HermesLedgerIngestionRound.commit(sweeps: [first], installationID: "inst", store: store)
        s127SQL(path, [s127ModelRow(session: "n1", model: "z-ai/glm-5.3-flash", provider: "custom",
                                    base: "https://inference-api.nousresearch.com/v1", input: 20, output: 2,
                                    cost: 0.002, status: "estimated", source: "provider_models_api",
                                    first: s127Ms(day, 9), last: s127Ms(day, 10, 30))])
        let second = HermesLedgerSourceReader.sweep(databasePath: path, profileID: "p", observedAtMs: s127Ms(day, 11))
        let outcome = try HermesLedgerIngestionRound.commit(sweeps: [second], installationID: "inst", store: store)
        let fact = outcome.receipts.flatMap(\.plan.facts).first
        s127Expect(fact?.provider == "nous-portal" && fact?.billingClass == .meteredAPI,
                   "`custom` routed to Nous is the Nous Portal, metered (\(fact?.provider ?? "-"))")
        s127Expect(fact?.money.map(\.kind) == [.estimatedAPI] && fact?.money.first?.amount.value == 1_000,
                   "Nous' own provider-priced estimate is API spend")
    } catch {
        s127Expect(false, "the live route test threw \(error)")
    }
}

// MARK: - Live lane: midnight spread and new keys after the rebuild

func testS127LiveLaneSpreadsMidnightGapsAndCountsNewKeysAfterRebuild() {
    let d0 = "2026-08-20"
    let d1 = "2026-08-21"
    let directory = s127Scratch("live-spread")
    defer { try? FileManager.default.removeItem(at: directory) }
    let hermesRoot = directory.appendingPathComponent("hermes", isDirectory: true)
    let profileDir = hermesRoot.appendingPathComponent("profiles/alpha", isDirectory: true)
    try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
    let path = profileDir.appendingPathComponent("state.db").path
    let codex = "https://chatgpt.com/backend-api/codex"
    func s1(input: Int, last: Int64) -> String {
        s127ModelRow(session: "s1", model: "gpt-5.6-sol", provider: "openai-codex", base: codex,
                     input: input, output: 0, first: s127Ms(d0, 10), last: last)
    }
    s127SQL(path, s127HermesDDL + [
        s127Session("s1", started: s127Ms(d0, 10)),
        s1(input: 1_000, last: s127Ms(d0, 11)),
        s127Message("s1", s127Ms(d0, 10, 15)),
        // An archived session: history counts it once, and un-archiving it
        // later must not count it again.
        s127Session("s3", started: s127Ms(d0, 9), archived: true),
        s127ModelRow(session: "s3", model: "gpt-5.6-sol", provider: "openai-codex", base: codex,
                     input: 300, output: 0, first: s127Ms(d0, 9), last: s127Ms(d0, 9, 30)),
    ])
    let (store, _) = s127Store(directory)
    defer { store.close() }
    func tokens() -> Int64 { s127HermesTokens(store) }
    do {
        let profiles = UsageLedgerHistoryRebuild.discoverHermesProfiles(hermesRoot: hermesRoot)
        let rebuilt = try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: profiles, openCodeDatabasePath: nil,
            proposedInstallationID: "inst", machineID: "m", nowMs: s127Ms(d0, 12)
        )
        s127Expect(rebuilt.completed && tokens() == 1_300, "the rebuild counts both sessions once (\(tokens()))")
        func round(at ms: Int64) throws -> HermesLedgerIngestionRound.Outcome {
            let sweep = HermesLedgerSourceReader.sweep(databasePath: path, profileID: "alpha", observedAtMs: ms)
            s127Expect(sweep.origin == .fresh && sweep.databasePath == path, "the live sweep carries its source path")
            return try HermesLedgerIngestionRound.commit(sweeps: [sweep], installationID: "inst", store: store)
        }

        // 1. The app was not looking over midnight: 1,000 new tokens between
        // the rebuild (d0 12:00) and last_seen (d1 02:00), with one message
        // before midnight and three after.
        s127SQL(path, [
            s1(input: 2_000, last: s127Ms(d1, 2)),
            s127Message("s1", s127Ms(d0, 23, 30)),
            s127Message("s1", s127Ms(d1, 1, 10)), s127Message("s1", s127Ms(d1, 1, 20)),
            s127Message("s1", s127Ms(d1, 1, 30)),
        ])
        let spread = try round(at: s127Ms(d1, 9))
        let spreadFacts = spread.receipts.flatMap(\.plan.facts)
        let byDay = Dictionary(spreadFacts.map { ($0.dayKey ?? "", $0) }, uniquingKeysWith: { $1 })
        s127Expect(spread.receipts.allSatisfy { $0.plan.coverage.isEmpty }, "nothing is left unattributed")
        s127Expect(byDay[d0]?.counts.inputTokens == 250 && byDay[d1]?.counts.inputTokens == 750,
                   "the gap follows the session's activity: 1 of 4 messages before midnight (\(byDay.mapValues { $0.counts.inputTokens ?? -1 }))")
        s127Expect(byDay[d0]?.quality == .estimated && byDay[d1]?.quality == .estimated,
                   "a multi-day spread is estimated")
        s127Expect(tokens() == 2_300, "every token once (\(tokens()))")

        // 2. A session started while the app was not looking, after the
        // rebuild: it has no baseline, so its whole amount is new usage.
        // Hermes writes the session row (0 tokens) before its first per-model
        // row: the session lane baselines it at zero, which must not block
        // the model row's attribution.
        s127SQL(path, [s127Session("s2", started: s127Ms(d1, 5))])
        _ = try round(at: s127Ms(d1, 9, 2))
        s127SQL(path, [
            s127ModelRow(session: "s2", model: "gpt-5.6-sol", provider: "openai-codex", base: codex,
                         input: 500, output: 0, first: s127Ms(d1, 5), last: s127Ms(d1, 6)),
        ])
        let fresh = try round(at: s127Ms(d1, 9, 5))
        let s2 = fresh.receipts.flatMap(\.plan.facts).filter { $0.childSessionID == "s2" }
        s127Expect(s2.count == 1 && s2.first?.dayKey == d1 && s2.first?.counts.inputTokens == 500
                   && s2.first?.quality == .reconstructed,
                   "a key first seen after the rebuild is counted in full on its own day")
        s127Expect(fresh.receipts.flatMap(\.plan.warnings).contains { $0.code == "first_observation_attributed" },
                   "with a typed notice")
        s127Expect(tokens() == 2_800, "every token once (\(tokens()))")

        // 3. Un-archiving a session the history already counted adds nothing.
        s127SQL(path, ["UPDATE sessions SET archived = 0 WHERE id = 's3';"])
        _ = try round(at: s127Ms(d1, 9, 10))
        s127Expect(tokens() == 2_800, "an un-archived session is not counted twice (\(tokens()))")

        // 4. A redone rebuild re-derives the same totals from source − facts.
        let marker = "history_rebuild.hermes." + HermesLedgerCursorKey.profileNamespace(profileID: "alpha")
        try store.commitRebuild(UsageLedgerRebuildBatch(metadata: [(marker, "interrupted")]))
        let redone = try UsageLedgerHistoryRebuild.run(
            store: store, hermesProfiles: profiles, openCodeDatabasePath: nil,
            proposedInstallationID: "inst", machineID: "m", nowMs: s127Ms(d1, 10)
        )
        s127Expect(redone.hermesProfilesRebuilt == ["alpha"] && tokens() == 2_800,
                   "a redone rebuild never double counts the live spread (\(tokens()))")
    } catch {
        s127Expect(false, "the live spread test threw \(error)")
    }
}

// MARK: - Report scope on the stable machine identity

func testRound4HermesTicksAddUpByHour() {
    let d1 = "2026-08-11"
    let d2 = "2026-08-12"
    let directory = s127Scratch("round4-hermes-hours")
    defer { try? FileManager.default.removeItem(at: directory) }
    let profileDir = directory.appendingPathComponent("hermes/profiles/alpha", isDirectory: true)
    try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
    let state = profileDir.appendingPathComponent("state.db").path
    let base = "https://api.deepseek.com/v1"
    func row(_ input: Int, _ output: Int, cost: Double, last: Int64) -> String {
        s127ModelRow(session: "s1", model: "deepseek-flash", provider: "deepseek", base: base, input: input,
                     output: output, cost: cost, status: "estimated", source: "official_docs_snapshot",
                     first: s127Ms(d1, 9), last: last)
    }
    s127SQL(state, s127HermesDDL + [s127Session("s1", started: s127Ms(d1, 9)), row(100, 10, cost: 0.001, last: s127Ms(d1, 9)),
                                    s127Message("s1", s127Ms(d1, 9, 5))])
    let (store, _) = s127Store(directory)
    defer { store.close() }
    do {
        try store.registerInstallation(installationID: "inst", machineID: "m", createdAtMs: 1)
        func tick(_ ms: Int64) throws {
            let sweep = HermesLedgerSourceReader.sweep(databasePath: state, profileID: "alpha", observedAtMs: ms)
            s127Expect(sweep.origin == .fresh, "the fixture sweeps fresh (\(sweep.warnings))")
            _ = try HermesLedgerIngestionRound.commit(sweeps: [sweep], installationID: "inst", store: store)
        }
        try tick(s127Ms(d1, 9, 30))  // baseline
        s127SQL(state, [row(400, 40, cost: 0.004, last: s127Ms(d1, 11)), s127Message("s1", s127Ms(d1, 11, 1))])
        try tick(s127Ms(d1, 11, 10))
        s127SQL(state, [row(1_000, 90, cost: 0.009, last: s127Ms(d1, 15)), s127Message("s1", s127Ms(d1, 15, 2))])
        try tick(s127Ms(d1, 15, 20))
        try tick(s127Ms(d1, 15, 40))  // unchanged: nothing new
        // Usage again the next morning, seen after a gap over midnight.
        s127SQL(state, [row(1_600, 150, cost: 0.015, last: s127Ms(d2, 8)), s127Message("s1", s127Ms(d2, 8, 3))])
        try tick(s127Ms(d2, 8, 30))
        let sources = HermesLedgerMeasurementSource.all
        round4ExpectHoursEqualDays(store, sources: sources, from: d1, to: d2, "Hermes live ticks")
        let hours = Set(((try? store.hourRows(fromUtcHour: s127Ms(d1, 0) / 3_600_000, toUtcHour: s127Ms(d2, 23) / 3_600_000,
                                              measurementSources: sources))?.rows ?? []).map(\.utcHour))
        s127Expect(hours.contains(s127Ms(d1, 11) / 3_600_000) && hours.contains(s127Ms(d1, 15) / 3_600_000),
                   "each tick's growth sits in its own hour (\(hours.sorted()))")
    } catch {
        s127Expect(false, "round 4 Hermes fixture failed: \(error)")
    }
}
