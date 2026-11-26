import Foundation
import ClaudeVisualizerCore
import VisualizerTestSupport

func runSelfHostedModelsTests() {
    func check(_ value: @autoclosure () -> Bool, _ message: String) {
        precondition(value(), "Self-hosted models: " + message)
    }
    SelfHostedModels.observe(endpoint: "http://fixture-live.local:8000/v1", model: "live-model", tokens: 100, identity: "a")
    SelfHostedModels.observe(endpoint: "http://fixture-live.local:8000/v1", model: "live-model", tokens: 200, identity: "b")
    SelfHostedModels.observe(endpoint: "http://fixture-live.local:8000/v1", model: "live-model", tokens: 100, identity: "a")
    check(SelfHostedModels.liveModels().first { $0.host == "fixture-live.local" }?.tokens == 300, "live models sum independent observations but deduplicate repeated scans")
    let matches = SelfHostedModels.suggestions("QWEN")
    check(!matches.isEmpty && matches.allSatisfy { $0.lowercased().contains("qwen") }, "case-insensitive catalogue substring search")
    check(!SelfHostedModels.suggestions("").contains("default"), "no fallback masquerades as published SKU")
    let counts = UsageLedgerCounts(totalTokens: 1_500_000, inputTokens: 1_000_000, cacheReadTokens: 100_000,
                                  cacheWriteTokens: 200_000, outputTokens: 200_000)
    let user = try! SelfHostedModels.Configuration(name: "My model", prices: ["2", "3", "0.5", "1"])
    let priced = SelfHostedModels.resolve(detectedModel: "default", configuration: user, counts: counts)
    check(priced.provenance == "your price" && priced.micros == 2_850_000, "four disjoint rates and distinct user provenance")
    let catalogue = try! SelfHostedModels.Configuration(name: matches[0], prices: ["999", "999", "999", "999"])
    let mapped = SelfHostedModels.resolve(detectedModel: "default", configuration: catalogue, counts: counts)
    check(mapped.provenance == "catalogue" && mapped.micros != priced.micros, "catalogue pick wins over user price")
    let local = try! SelfHostedModels.Configuration(name: "My local model", prices: ["", "", "", ""])
    let unpriced = SelfHostedModels.resolve(detectedModel: "default", configuration: local, counts: counts)
    check(unpriced.micros == 0 && unpriced.provenance == "no price" && unpriced.tokens == 1_500_000, "unpriced retains tokens and explicit zero/no-price state")
    for bad in ["-1", "nan", "inf", "1e9", "1000001", "1,2", "1.1234567"] {
        check((try? SelfHostedModels.Configuration(name: "My model", prices: [bad, "", "", ""])) == nil, "reject invalid decimal: " + bad)
    }
    let scratch = IsolatedDefaults("self-hosted-fixture")
    defer { scratch.remove() }
    let defaults = scratch.defaults
    try! SelfHostedModels.save(user, host: "http://node.local:8000/v1", detectedModel: "default", defaults: defaults)
    check(SelfHostedModels.configuration(host: "node.local", model: "default", defaults: defaults) == user, "host+detected-model local setting")
    check(SelfHostedModels.configuration(host: "other.local", model: "default", defaults: defaults) == nil, "never crosses machines")
    check((try? SelfHostedModels.save(user, host: "https://api.example.com", detectedModel: "default", defaults: defaults)) == nil, "public host rejected")
    check(UsagePricingResolution.model("default", provider: "self-hosted", billing: .localSelfHosted, day: "2026-09-20", ownerMapping: .empty) == "default", "generic model unchanged without owner mapping")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("self-hosted-models-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults)
        _ = try store.adoptLocalInstallation(proposedInstallationID: "fixture", machineID: "fixture", createdAtMs: 1)
        let fact = UsageLedgerFact(installationID: "fixture", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage, sourceEventID: "fixture", sourceRevision: 1,
            harness: .hermes, profileID: "fixture", childSessionID: "session", provider: "self-hosted", model: "default",
            billingClass: .localSelfHosted, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-10-25",
            counts: counts, money: [], sourceAtMs: Int64(AccountingCalendar.date(fromDayKey: "2026-10-25")!.timeIntervalSince1970 * 1000), observedAtMs: Int64(AccountingCalendar.date(fromDayKey: "2026-10-25")!.timeIntervalSince1970 * 1000))
        var componentFact = fact
        componentFact.counts.totalTokens = nil
        var componentDocument = PeerUsageExchange.Document(installationID: "fixture", machineID: "fixture", machineName: nil, ledgerSchema: 6, facts: [componentFact])
        componentDocument.selfHostedPrices[componentFact.measurementSource + "|" + componentFact.sourceEventID] = priced
        let componentRoundtrip = try PeerUsageExchange.decode(PeerUsageExchange.encode(componentDocument))
        check(componentRoundtrip.selfHostedPrices.values.first?.provenance == "your price", "peer keeps price provenance when only disjoint token components are recorded")
        _ = try store.apply(facts: [fact])
        try store.recordSelfHostedRoute(installation: "fixture", profile: "fixture", session: "session", model: "default", endpoint: "http://node.local:8000/v1")
        check(try! store.detectedSelfHostedModels() == [.init(host: "node.local", model: "default", tokens: 1_500_000)], "ledger discovery keeps host and original detected bucket")
        let wire = try PeerUsageExchange.encode(PeerUsageExchange.document(store: store, machineName: nil, shareNames: false, defaults: defaults))
        let decoded = try PeerUsageExchange.decode(wire)
        check(decoded.selfHostedPrices.values.first?.provenance == "your price", "peer projection keeps your-price provenance, not settings")
        let peer = try UsageLedgerStore(path: root.appendingPathComponent("peer.db").path, selfHostedDefaults: defaults)
        _ = try peer.adoptLocalInstallation(proposedInstallationID: "other", machineID: "other", createdAtMs: 1)
        _ = PeerUsageExchange.importDocument(body: wire, store: peer, localMachineID: "other", nowMs: 1_900_000_000_000)
        let peerRows = try peer.query(.init(periodFrom: "2026-10-25", periodTo: "2026-10-25", measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage]), grouping: [.model], limit: 100).aggregates
        check(peerRows.first?.userPricedFacts == 1 && peerRows.first?.money.subscriptionAPIEquivalent.value == 2_850_000, "peer applies projected value and your-price provenance without private host")
        try SelfHostedModels.save(local, host: "node.local", detectedModel: "default", defaults: defaults)
        let unpricedWire = try PeerUsageExchange.encode(PeerUsageExchange.document(store: store, machineName: nil, shareNames: false, defaults: defaults))
        let refresh = PeerUsageExchange.importDocument(body: unpricedWire, store: peer, localMachineID: "other", nowMs: 1_900_000_000_001)
        if case .imported = refresh {} else { fatalError("peer price-only changes must refresh unchanged facts") }
        let noPricePeer = try peer.query(.init(periodFrom: "2026-10-25", periodTo: "2026-10-25", measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage]), grouping: [.model], limit: 100).aggregates[0]
        check(noPricePeer.noPriceTokens == 1_500_000 && noPricePeer.money.subscriptionAPIEquivalent.value == 0 && noPricePeer.userPricedFacts == 0, "peer price-only changes preserve tokens and no-price provenance")
        let wireText = String(data: try PeerUsageExchange.inflateForTesting(unpricedWire, limit: PeerUsageExchange.maximumDocumentBytes), encoding: .utf8) ?? ""
        check(!wireText.contains("node.local"), "peer projection never exports private endpoint")
        try SelfHostedModels.save(user, host: "node.local", detectedModel: "default", defaults: defaults)
        peer.close()
        store.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let reader = try UsageLedgerStore.openReadOnly(path: path, selfHostedDefaults: defaults)
        let filter = UsageLedgerFilter(periodFrom: "2026-10-25", periodTo: "2026-10-25", measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage])
        let priced = try reader.query(filter, grouping: [.model], limit: 100).aggregates[0]
        check(priced.groupKey == ["My model"] && priced.money.subscriptionAPIEquivalent.value == 2_850_000, "query uses local name and your price")
        check(priced.userPricedFacts == 1, "your price is distinct query provenance")
        let history = try UsageHistoryCollector.collect(store: reader, measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage], fromDay: "2026-10-25", toDay: "2026-10-25")
        check(history.dayModelCells.first?.metrics.userPricedFacts == 1, "your price reaches native/web history vectors")
        try SelfHostedModels.save(local, host: "node.local", detectedModel: "default", defaults: defaults)
        let free = try reader.query(filter, grouping: [.model], limit: 100).aggregates[0]
        check(free.noPriceTokens == 1_500_000, "no price token count reaches queries")
        check(free.counters.totalTokens == 1_500_000 && free.money.subscriptionAPIEquivalent.value == 0 && free.pricingGaps["noAPIEquivalent"] == 1, "save applies without re-ingestion and no-price keeps tokens")
        try SelfHostedModels.save(catalogue, host: "node.local", detectedModel: "default", defaults: defaults)
        let picked = try reader.query(filter, grouping: [.model], limit: 100).aggregates[0]
        check(picked.money.subscriptionAPIEquivalent.value == mapped.micros, "catalogue price wins in SQL too")
        reader.close()
        check(try! Data(contentsOf: URL(fileURLWithPath: path)) == before, "query-time edits never mutate ledger bytes")
    } catch { fatalError("Self-hosted SQL fixture: \(error)") }
    print("Self-hosted model regression checks passed")
}
