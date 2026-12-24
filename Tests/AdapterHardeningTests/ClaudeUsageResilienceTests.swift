import Foundation
import ClaudeVisualizerCore

private final class SyntheticClaudeProbe: @unchecked Sendable {
    private let lock = NSLock()
    var outputs: [Data?]
    private(set) var count = 0
    init(_ outputs: [Data?]) { self.outputs = outputs }
    func read(_ url: URL) -> Data? {
        lock.lock(); defer { lock.unlock() }
        let value = outputs[min(count, outputs.count - 1)]
        count += 1
        return value
    }
}

func claudeUsageResilienceTracer() async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(1800))
    let success = Data("{\"ok\":true,\"five_hour\":{\"utilization\":36,\"resets_at\":\"\(reset)\"}}".utf8)
    let zero = Data("{\"ok\":true,\"five_hour\":{\"utilization\":0,\"resets_at\":\"\(reset)\"}}".utf8)
    let fixture = SyntheticClaudeProbe([success, Data("{\"ok\":false,\"reason\":\"access_blocked\"}".utf8), zero])
    let service = ClaudeQuotaScanService(probe: { fixture.read($0) })
    let home = URL(fileURLWithPath: "/synthetic-unused")
    guard case .observation(let initial) = await service.scanIfNeeded(claudeHome: home, now: now) else {
        check(false, "synthetic successful production scan"); return
    }
    check(initial.fiveHour?.usedPercentage == 36 && initial.sevenDay == nil, "partial window stays partial")
    if case .observation = await service.scanIfNeeded(claudeHome: home, now: now.addingTimeInterval(301)) {
        check(false, "current read failure must not be hidden by cached success")
    }
    _ = await service.scanIfNeeded(claudeHome: home, now: now.addingTimeInterval(310))
    check(fixture.count == 2, "failure retry is bounded")
    guard case .observation(let recovered) = await service.scanIfNeeded(claudeHome: home, now: now.addingTimeInterval(332)) else {
        check(false, "automatic read recovery at bounded retry"); return
    }
    check(recovered.fiveHour?.usedPercentage == 0, "true zero recovers without refresh or invented zero")
    check(recovered.fiveHour?.observedAt == now.addingTimeInterval(332), "only successful read advances observation time")
    check(initial.fiveHour?.observedAt == now, "last-good timestamp is unchanged")
    check(RateLimitDisplayValue(window: initial.fiveHour, now: now.addingTimeInterval(1900)).percentage == nil,
          "reset-past retained reading cannot become current zero")
    let withheld = initial.withholdingCurrentRead()
    check(RateLimitDisplayValue(window: withheld.fiveHour, now: now.addingTimeInterval(301)).percentage == nil,
          "production publication seam withholds failed current read")
    check(withheld.fiveHour?.usedPercentage == 36 && withheld.fiveHour?.observedAt == now,
          "withheld quota retains last-good value and original time")
    check(!PeerRules.mayAdoptPeerQuota(localFingerprint: nil, local: withheld),
          "read failure cannot enable anonymous peer adoption over prior local evidence")
    let failedHealth = ClaudeQuotaReadHealth(failureCode: .accessBlocked, attemptedAt: now.addingTimeInterval(301))
    check(failedHealth.failureCode?.message.contains("login") == false, "blocked read never prescribes login")
    let healthy = await service.health
    check(healthy?.failureCode == nil && healthy?.attemptedAt == now.addingTimeInterval(332), "success clears health only after a successful attempt")
    let refusal = SyntheticClaudeProbe([success, Data("{\"ok\":false,\"reason\":\"http_401\"}".utf8)])
    let switched = ClaudeQuotaScanService(probe: { refusal.read($0) })
    _ = await switched.scanIfNeeded(claudeHome: home, scope: "account-a", now: now)
    if case .observation = await switched.scanIfNeeded(claudeHome: home, scope: "account-b", now: now.addingTimeInterval(1)) {
        check(false, "account switch cannot reuse another account's cached success")
    }
    check(refusal.count == 2, "switch forces independent proof without waiting for old cache")
    let refusedHealth = await switched.health
    check(refusedHealth?.failureCode == .http401, "credential refusal remains distinct from absence")
    for failure in ClaudeQuotaReadFailure.allCases {
        let output = Data("{\"ok\":false,\"reason\":\"\(failure.rawValue)\"}".utf8)
        check(ClaudeQuotaReadFailure.decode(output) == failure, "bounded failure survives decode")
    }
    let peerWindow = PeerRateWindow(usagePercent: 44, reportedPercent: 44, resetsAt: now.addingTimeInterval(1800),
                                    observedAt: now.addingTimeInterval(-1), isStale: false)
    let peer = PeerRateLimits(fiveHour: peerWindow, weekly: nil, weeklyAccountFingerprint: "account-a")
    let rescued = PeerRules.sharedRateLimits(local: withheld, localAccountFingerprint: "account-a", peer: peer,
        peerFreshness: .live, now: now.addingTimeInterval(301))
    check(RateLimitDisplayValue(window: rescued?.fiveHour, now: now.addingTimeInterval(301)).percentage == 44,
          "fresh eligible peer must beat a retained failed local reading for the same window")
    let fallback = PeerRules.sharedRateLimits(local: nil, localAccountFingerprint: "account-a", peer: peer, peerFreshness: .live, now: now)
    check(fallback?.fiveHour?.usedPercentage == 44 && fallback?.fiveHour?.observedAt == now.addingTimeInterval(-1), "same-account fresh peer fills failed local quota without re-dating")
    check(PeerRules.sharedRateLimits(local: nil, localAccountFingerprint: "account-b", peer: peer, peerFreshness: .live, now: now) == nil, "different account cannot rescue quota")
    check(PeerRules.sharedRateLimits(local: nil, localAccountFingerprint: "account-a", peer: peer, peerFreshness: .stale, now: now) == nil, "down peer cannot rescue quota")
    check(PeerRules.sharedRateLimits(local: nil, localAccountFingerprint: "account-a", peer: peer, peerFreshness: .live, now: now.addingTimeInterval(601)) == nil, "old peer proof expires")
    // A Mac can show peer-supplied usage while its LOCAL reader
    // reports expiry. Provenance must follow the exact per-window selection,
    // not merely the presence of a connected peer or a failed local reader.
    let selected = PeerRules.sharedQuotaSelection(local: withheld, localAccountFingerprint: "account-a",
        peer: peer, peerFreshness: .live, now: now.addingTimeInterval(301))
    check(selected.peerRateLimits?.fiveHour?.usedPercentage == 44, "winning peer window is attributed to Other Mac")
    check(selected.peerRateLimits?.fiveHour?.observedAt == peerWindow.observedAt, "peer attribution preserves original observation age")
    check(selected.rateLimits?.fiveHour?.usedPercentage == rescued?.fiveHour?.usedPercentage, "attribution and displayed selection agree")
    let localWeekly = RateLimits.RateWindow(usedPercentage: 6, resetsAt: now.addingTimeInterval(3600),
        windowType: .sevenDay, canBeStaleImmediatelyAfterReset: false, observedAt: now)
    let mixed = PeerRules.sharedQuotaSelection(local: RateLimits(sevenDay: localWeekly),
        localAccountFingerprint: "account-a", peer: peer, peerFreshness: .live, now: now)
    check(mixed.rateLimits?.sevenDay?.usedPercentage == 6 && mixed.peerRateLimits?.sevenDay == nil,
          "local weekly is not falsely attributed to peer supplying only five-hour")
    check(mixed.peerRateLimits?.fiveHour?.usedPercentage == 44, "partial peer contribution remains explicit")
    let localWins = PeerRules.sharedQuotaSelection(local: RateLimits(fiveHour: .init(usedPercentage: 21,
        resetsAt: now.addingTimeInterval(1800), windowType: .fiveHour,
        canBeStaleImmediatelyAfterReset: false, observedAt: now)), localAccountFingerprint: "account-a",
        peer: peer, peerFreshness: .live, now: now)
    check(localWins.peerRateLimits == nil && localWins.rateLimits?.fiveHour?.usedPercentage == 21,
          "connected but losing peer receives no source label")
    let disconnected = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: "account-a",
        peer: nil, peerFreshness: .live, now: now)
    check(disconnected.rateLimits == nil && disconnected.peerRateLimits == nil,
          "disconnect removes peer provenance with peer data, not after a credential refresh")
    for (account, freshness, at) in [("account-b", PeerRules.Freshness.live, now),
                                     ("account-a", .stale, now),
                                     ("account-a", .live, now.addingTimeInterval(601)),
                                     ("account-a", .live, now.addingTimeInterval(1900))] {
        let rejected = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: account,
            peer: peer, peerFreshness: freshness, now: at)
        check(rejected.peerRateLimits == nil, "wrong account, disconnected, expired or reset peer never appears current")
    }
    let adopted = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: nil,
        peer: peer, peerFreshness: .live, now: now)
    check(adopted.peerRateLimits?.fiveHour?.usedPercentage == 44, "existing no-local-evidence adoption stays attributed without changing policy")
    let fable = PeerRateWindow(usagePercent: 0, reportedPercent: 0, resetsAt: now.addingTimeInterval(3600),
                              observedAt: now.addingTimeInterval(-20), isStale: false)
    let scopedPeer = PeerRateLimits(fiveHour: peerWindow, weekly: nil, fableWeekly: fable,
                                   weeklyAccountFingerprint: "account-a")
    let scoped = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: "account-a",
        peer: scopedPeer, peerFreshness: .live, now: now)
    check(scoped.peerRateLimits?.fableWeekly?.usedPercentage == 0, "real peer Fable zero remains a current attributed reading")
    check(scoped.peerRateLimits?.sevenDay == nil, "Fable source does not invent account-wide weekly source")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for surface in ["SessionListView", "DetailWindowView"] {
        let text = try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Views/\(surface).swift"))
        check(text.contains("peerRateLimits:") && text.contains("scanner.sharedClaudePeerRateLimits"), "\(surface) wires selected peer source into production view")
    }
    let views = root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Views")
    for name in ["SessionListView", "DetailWindowView"] {
        let surface = try String(contentsOf: views.appendingPathComponent("\(name).swift"))
        check(!surface.contains("ClaudeQuotaReadHealthView"), "primary \(name) must not render reader-health prose")
    }
    let rateView = try String(contentsOf: views.appendingPathComponent("RateLimitsView.swift"))
    check(!rateView.contains("Claude usage from Other Mac") && !rateView.contains("Local Claude reader:"),
          "quota bars contain no diagnostic sentences")
    let fullRows = String(rateView.components(separatedBy: "private func rateLimitBar(").last ?? "")
    check(!fullRows.contains("QuotaPeerTag("), "full quota rows never repeat the account computer badge")
    check(rateView.contains("QuotaPeerTag(label: peerLabel, rateLimits: rateLimits"), "full quota provider heading owns the one badge")
    check(fullRows.contains("QuotaPeerTag.readingHelp"), "individual full rows retain peer observation help without icons")
    let dashboard = try String(contentsOf: views.appendingPathComponent("DetailWindowView.swift"))
    let compactLine = String((dashboard.components(separatedBy: "private static func compactLimitLine(").last ?? "").components(separatedBy: "// MARK:").first ?? "")
    let compactLineView = try String(contentsOf: views.appendingPathComponent("CompactLimitLine.swift"))
    check(!compactLine.contains("QuotaPeerTag(") && !compactLineView.contains("QuotaPeerTag"), "compact bars never reserve a repeated peer-icon column")
    check(dashboard.contains("limitGroupLabel(\"Claude\", peerRateLimits:"), "dashboard badge belongs to Claude account heading")
    check(compactLine.contains("QuotaPeerTag.readingHelp"), "compact row observation details remain in help")
    let menu = try String(contentsOf: views.appendingPathComponent("SessionListView.swift"))
    check(menu.contains("QuotaPeerTag(label: provider == .claude ? scanner.claudeQuotaAccountLabel : scanner.codexQuotaAccountLabel"), "menu badge belongs to provider heading, not each window")
    let diagnostics = try String(contentsOf: views.appendingPathComponent("SettingsDirectoryView.swift"))
    check(diagnostics.contains("scanner.claudeQuotaReadHealth"), "reader failure remains visible in Diagnostics, not hidden")
    let raw: [String: Any] = ["rateLimits": ["claude": ["readHealth": ["failureCode": "access_blocked",
        "attemptedAt": ISO8601DateFormatter().string(from: now), "stderr": "never-export"]]]]
    let projected = try NetworkStateProjection.encode(JSONSerialization.data(withJSONObject: raw))
    let text = String(decoding: projected, as: UTF8.self)
    check(text.contains("access_blocked") && !text.contains("never-export") && !text.contains("stderr"), "network source health is allowlisted without raw detail")
    let bundle = VisualizerLocalization.bundle
    if let path = bundle.path(forResource: "fr", ofType: "lproj"), let french = Bundle(path: path) {
        check(VisualizerLocalization.text(ClaudeQuotaReadFailure.timeout.message, bundle: french).contains("Délai"),
              "actual Core French bundle translates health")
        check(VisualizerLocalization.text("Local Claude reader", bundle: french).contains("locale"),
              "French scopes local-reader health")
        check(VisualizerLocalization.text("On %@ · observed %@", bundle: french).contains("relevé"),
              "French identifies peer observation rather than refresh-attempt age")
    } else { check(false, "French localization bundle exists") }
    print("PASS: actual Claude scan failure/recovery and peer eligibility tracer")
}
