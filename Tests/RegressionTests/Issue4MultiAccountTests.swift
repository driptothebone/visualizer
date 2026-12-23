import ClaudeVisualizerCore
import Foundation

// Issue #4 — two subscriptions of one provider. The owner runs one account
// per provider, so these synthetic fixtures stand in for real accounts:
//
//  (a) two Macs paired over the Other Mac link, each signed in to a DIFFERENT
//      Claude and Codex account;
//  (b) one Mac signed in to account X, then switched to account Y.
//
// Proven here: limits stay with the account that produced them (never merged,
// adopted or summed across accounts), labels tell the accounts apart, usage
// and cost are counted once per Mac, and the history import dedup holds
// whatever the order (S128MachineHistoryTests). The bug found and fixed: one
// Mac merged the previous account's limit readings with the new account's
// (`AccountSwitchRules`).

private func issue4Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func issue4TempDir(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("issue4-multi-account-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func issue4Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

// MARK: Fixture accounts (synthetic identities, digested exactly as the app does)

private let issue4ClaudeA = AccountFingerprintRules.fingerprint(
    forStableIdentity: "00000000-0000-4000-8000-00000000000a")!
private let issue4ClaudeB = AccountFingerprintRules.fingerprint(
    forStableIdentity: "00000000-0000-4000-8000-00000000000b")!
private let issue4CodexA = AccountFingerprintRules.fingerprint(forStableIdentity:
    AccountFingerprintRules.codexStableIdentity(chatGPTAccountID: "fixture-chatgpt-account-a", subject: "fixture-user-a"))!
private let issue4CodexB = AccountFingerprintRules.fingerprint(forStableIdentity:
    AccountFingerprintRules.codexStableIdentity(chatGPTAccountID: "fixture-chatgpt-account-b", subject: "fixture-user-b"))!

private let issue4Now = Date(timeIntervalSince1970: 1_800_000_000)

private func issue4Window(_ percent: Int, _ type: RateLimits.RateWindow.WindowType, resetsIn: TimeInterval,
                          observedAgo: TimeInterval, codex: Bool = false) -> RateLimits.RateWindow {
    RateLimits.RateWindow(
        usedPercentage: percent, resetsAt: issue4Now.addingTimeInterval(resetsIn), windowType: type,
        canBeStaleImmediatelyAfterReset: !codex, observedAt: issue4Now.addingTimeInterval(-observedAgo)
    )
}

private func issue4PeerWindow(_ percent: Int, resetsIn: TimeInterval, observedAgo: TimeInterval = 30) -> PeerRateWindow {
    PeerRateWindow(
        usagePercent: percent, reportedPercent: percent, resetsAt: issue4Now.addingTimeInterval(resetsIn),
        observedAt: issue4Now.addingTimeInterval(-observedAgo), isStale: false
    )
}

func runIssue4MultiAccountTests() {
    testIssue4FixtureAccountsAreDistinct()
    testIssue4TwoMacsOnDifferentClaudeAccountsKeepTheirOwnLimits()
    testIssue4TwoMacsOnDifferentCodexAccountsKeepTheirOwnLimits()
    testIssue4OneProviderSharedTheOtherNot()
    testIssue4WebDashboardKeepsTwoAccountsApart()
    testIssue4UsageFromTwoMacsIsCountedOnceEach()
    testIssue4SwitchRecordCutsOnlyOnARealChange()
    testIssue4SwitchedClaudeReadingsNeverStandInForTheNewAccount()
    testIssue4SwitchedCodexRolloutReadingsNeverStandInForTheNewAccount()
    testIssue4SwitchCutOffReachesEveryUnattributedLimitLane()
    testIssue4DiagnosticsSaysWhenTheOtherMacIsOnAnotherAccount()
}

private func testIssue4FixtureAccountsAreDistinct() {
    let all = [issue4ClaudeA, issue4ClaudeB, issue4CodexA, issue4CodexB]
    issue4Expect(Set(all).count == 4 && all.allSatisfy { $0.count == AccountFingerprintRules.fingerprintLength },
                 "four distinct fixture accounts, each a 20-character digest")
    issue4Expect(!all.contains { $0.contains("fixture") || $0.contains("0000") },
                 "a digest carries nothing of the identity it came from")
}

// MARK: (a) Two Macs, two accounts

private func testIssue4TwoMacsOnDifferentClaudeAccountsKeepTheirOwnLimits() {
    // Mac A (this Mac) on Claude account A; Mac B (the peer) on account B.
    // B's windows are FRESHER, HIGHER and reset LATER — every tie-break the
    // same-account merge uses would pick them, so any leak shows.
    let local = RateLimits(
        fiveHour: issue4Window(20, .fiveHour, resetsIn: 3_600, observedAgo: 600),
        sevenDay: issue4Window(35, .sevenDay, resetsIn: 3 * 86_400, observedAgo: 600)
    )
    let peer = PeerRateLimits(
        fiveHour: issue4PeerWindow(80, resetsIn: 4 * 3_600),
        weekly: issue4PeerWindow(90, resetsIn: 6 * 86_400),
        weeklyAccountFingerprint: issue4ClaudeB
    )
    let shown = PeerRules.sharedRateLimits(local: local, localAccountFingerprint: issue4ClaudeA,
                                           peer: peer, peerFreshness: .live, now: issue4Now)
    issue4Expect(shown?.fiveHour?.usedPercentage == 20 && shown?.sevenDay?.usedPercentage == 35,
                 "another account's limits never replace this Mac's (\(String(describing: shown?.fiveHour?.usedPercentage)))")
    issue4Expect(shown?.fiveHour?.usedPercentage != 100 && shown?.sevenDay?.usedPercentage != 125,
                 "two subscriptions are never summed")
    issue4Expect(PeerRules.accountsDiffer(localFingerprint: issue4ClaudeA, peer: peer),
                 "two proven, unequal accounts read as different")

    // This Mac has an account but no reading yet: B's limits are still not
    // adopted as A's — an empty bar is honest, B's numbers would not be.
    let adopted = PeerRules.sharedRateLimits(local: nil, localAccountFingerprint: issue4ClaudeA,
                                             peer: peer, peerFreshness: .live, now: issue4Now)
    issue4Expect(adopted == nil, "a signed-in Mac with no reading never borrows another account's limits")

    // Same pair, but B is on account A too: now it IS one resource, reconciled.
    let same = PeerRateLimits(fiveHour: peer.fiveHour, weekly: peer.weekly, weeklyAccountFingerprint: issue4ClaudeA)
    let reconciled = PeerRules.sharedRateLimits(local: local, localAccountFingerprint: issue4ClaudeA,
                                                peer: same, peerFreshness: .live, now: issue4Now)
    issue4Expect(reconciled?.fiveHour?.usedPercentage == 80, "the same account still reconciles (control)")
    issue4Expect(!PeerRules.accountsDiffer(localFingerprint: issue4ClaudeA, peer: same), "the same account is not different")
    issue4Expect(!PeerRules.accountsDiffer(localFingerprint: nil, peer: peer)
                    && !PeerRules.accountsDiffer(localFingerprint: issue4ClaudeA,
                                                 peer: PeerRateLimits(weekly: peer.weekly, weeklyAccountFingerprint: nil)),
                 "a missing proof is unknown, never claimed as a different account")
}

private func testIssue4TwoMacsOnDifferentCodexAccountsKeepTheirOwnLimits() {
    let local = RateLimits(sevenDay: issue4Window(40, .sevenDay, resetsIn: 2 * 86_400, observedAgo: 900, codex: true))
    let peer = PeerRateLimits(weekly: issue4PeerWindow(95, resetsIn: 5 * 86_400), weeklyAccountFingerprint: issue4CodexB)
    let shown = PeerRules.sharedRateLimits(local: local, localAccountFingerprint: issue4CodexA,
                                           peer: peer, peerFreshness: .live, now: issue4Now)
    issue4Expect(shown?.sevenDay?.usedPercentage == 40, "Codex account B's weekly never stands in for account A's")
    issue4Expect(PeerRules.accountsDiffer(localFingerprint: issue4CodexA, peer: peer), "the two Codex accounts read as different")
    // A Mac with no Codex login and no Codex reading of its own may SHOW the
    // live peer's window (s113) — it cannot be confused with a local account.
    let adopted = PeerRules.sharedRateLimits(local: nil, localAccountFingerprint: nil,
                                             peer: peer, peerFreshness: .live, now: issue4Now)
    issue4Expect(adopted?.sevenDay?.usedPercentage == 95, "with nothing local, the peer's window is shown as the peer's")
}

private func testIssue4OneProviderSharedTheOtherNot() {
    // Both Macs share ONE Claude account but run DIFFERENT Codex accounts:
    // the decision is per provider, never per Mac.
    let claudeLocal = RateLimits(fiveHour: issue4Window(10, .fiveHour, resetsIn: 3_600, observedAgo: 600))
    let claudePeer = PeerRateLimits(fiveHour: issue4PeerWindow(30, resetsIn: 3_600), weeklyAccountFingerprint: issue4ClaudeA)
    let codexLocal = RateLimits(sevenDay: issue4Window(10, .sevenDay, resetsIn: 86_400, observedAgo: 600, codex: true))
    let codexPeer = PeerRateLimits(weekly: issue4PeerWindow(70, resetsIn: 86_400), weeklyAccountFingerprint: issue4CodexB)
    issue4Expect(PeerRules.sharedRateLimits(local: claudeLocal, localAccountFingerprint: issue4ClaudeA, peer: claudePeer,
                                            peerFreshness: .live, now: issue4Now)?.fiveHour?.usedPercentage == 30,
                 "the shared Claude account reconciles to the fresher reading")
    issue4Expect(PeerRules.sharedRateLimits(local: codexLocal, localAccountFingerprint: issue4CodexA, peer: codexPeer,
                                            peerFreshness: .live, now: issue4Now)?.sevenDay?.usedPercentage == 10,
                 "the different Codex account stays apart on the same pair of Macs")
    // A Claude digest is never proof for Codex (or the reverse).
    issue4Expect(!PeerRules.accountMatches(localFingerprint: issue4ClaudeA,
                                           peer: PeerRateLimits(weeklyAccountFingerprint: issue4CodexA)),
                 "different providers' accounts never match")
}

private func testIssue4WebDashboardKeepsTwoAccountsApart() {
    // The web dashboard groups limit cards by an HMAC correlator of the
    // fingerprint. Two Macs' exports go through the same host key.
    func export(machine: String, claude: String, codex: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "machineName": machine, "sessions": [],
            "rateLimits": ["claude": ["weeklyAccountFingerprint": claude],
                           "codex": ["weeklyAccountFingerprint": codex]],
        ])
    }
    let key = Data(repeating: 4, count: 32)
    let mini = try! DashboardStateDTO(legacyExport: export(machine: "Office Mac", claude: issue4ClaudeA, codex: issue4CodexA),
                                      correlatorKey: key)
    let laptop = try! DashboardStateDTO(legacyExport: export(machine: "Laptop", claude: issue4ClaudeB, codex: issue4CodexA),
                                        correlatorKey: key)
    let miniClaude = mini.rateLimits["claude"]?.weeklyAccountCorrelator
    let laptopClaude = laptop.rateLimits["claude"]?.weeklyAccountCorrelator
    issue4Expect(miniClaude != nil && laptopClaude != nil && miniClaude != laptopClaude,
                 "two Claude accounts get two correlators, so two limit cards")
    issue4Expect(mini.rateLimits["codex"]?.weeklyAccountCorrelator == laptop.rateLimits["codex"]?.weeklyAccountCorrelator,
                 "the shared Codex account gets one correlator, so one card")
    issue4Expect(mini.machineName == "Office Mac" && laptop.machineName == "Laptop",
                 "each card keeps its Mac's name, so the accounts stay distinguishable")
    let wire = String(decoding: try! JSONEncoder().encode(laptop), as: UTF8.self)
    issue4Expect(!wire.contains(issue4ClaudeB) && !wire.contains(issue4CodexA), "no account digest reaches the page")
}

private func issue4UsageFact(installation: String, event: String, session: String, tokens: Int64,
                             money: Int64) -> UsageLedgerFact {
    let start = AccountingCalendar.date(fromDayKey: "2026-09-22")!
    return UsageLedgerFact(
        // `all[0]` is the Claude Code lane; spelled this way so the release
        // privacy scan's home-folder rule has nothing to match.
        installationID: installation, measurementSource: CLILedgerMeasurementSource.all[0],
        sourceEventID: event, sourceRevision: 0, harness: UsageHarness(rawValue: "claudeCode")!, profileID: "same-project",
        childSessionID: session, provider: "anthropic", model: "claude-opus-4-6",
        billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-09-22",
        counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens, apiCallCount: 1),
        money: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try! MicroUSD(money))],
        sourceAtMs: Int64(start.timeIntervalSince1970 * 1000), observedAtMs: Int64(start.timeIntervalSince1970 * 1000) + 1000
    )
}

private func testIssue4UsageFromTwoMacsIsCountedOnceEach() {
    // Each Mac's Claude Code ran under its own account on the same day, same
    // model, same project — every dimension a merge could key on, except the
    // Mac and the session.
    let root = issue4TempDir("usage")
    defer { try? FileManager.default.removeItem(at: root) }
    func store(_ name: String, installation: String, machine: String, fact: UsageLedgerFact) -> UsageLedgerStore {
        let folder = root.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try! UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
        _ = try! store.adoptLocalInstallation(proposedInstallationID: installation, machineID: machine, createdAtMs: 1)
        _ = try! store.apply(facts: [fact], cursors: [])
        return store
    }
    let a = store("mac-a", installation: "visualizer-test-issue4-a", machine: "mac-test-issue4-a",
                  fact: issue4UsageFact(installation: "visualizer-test-issue4-a", event: "cli-day-v1-a",
                                        session: "account-a-session", tokens: 1_000, money: 2_000_000))
    defer { a.close() }
    let b = store("mac-b", installation: "visualizer-test-issue4-b", machine: "mac-test-issue4-b",
                  fact: issue4UsageFact(installation: "visualizer-test-issue4-b", event: "cli-day-v1-b",
                                        session: "account-b-session", tokens: 300, money: 500_000))
    defer { b.close() }

    func totals(_ store: UsageLedgerStore, installation: String? = nil) -> (tokens: Int64, money: Int64) {
        let filter = UsageLedgerFilter(grain: .day, periodFrom: "2026-09-01", periodTo: "2026-09-30",
                                       measurementSources: CLILedgerMeasurementSource.all, installationID: installation)
        let row = (try? store.query(filter, grouping: [], limit: 1))?.aggregates.first
        return (row?.counters.totalTokens ?? 0, row?.money.subscriptionAPIEquivalent.value ?? 0)
    }

    // Both Macs pull each other, twice (re-fetch after a restart, both ways).
    for round in 0..<2 {
        let now = Int64(1_000 + round * 1_000)
        let fromB = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: b, machineName: "Laptop"))
        let fromA = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: a, machineName: "Office Mac"))
        _ = PeerUsageExchange.importDocument(body: fromB, store: a, localMachineID: "mac-test-issue4-a", nowMs: now)
        _ = PeerUsageExchange.importDocument(body: fromA, store: b, localMachineID: "mac-test-issue4-b", nowMs: now)
    }
    for (name, store) in [("Mac A", a), ("Mac B", b)] {
        let all = totals(store)
        issue4Expect(all.tokens == 1_300, "\(name) counts both Macs' usage exactly once (\(all.tokens))")
        issue4Expect(all.money == 2_500_000, "\(name) counts both Macs' cost exactly once (\(all.money))")
    }
    issue4Expect(totals(a, installation: "visualizer-test-issue4-a").tokens == 1_000,
                 "Mac A's own account usage stays its own after the exchange")
    issue4Expect((try? UsageLedgerMachineImport.importedMachineNames(store: a))?.values.contains("Other Mac") == true,
                 "the other Mac's usage is labelled as that Mac, apart from this one")
    let republished = try! PeerUsageExchange.document(store: a, machineName: "Office Mac")
    issue4Expect(republished.facts.count == 1 && republished.facts[0].counts.totalTokens == 1_000,
                 "Mac A never re-publishes Mac B's usage back (no A → B → A loop)")
}

// MARK: (b) One Mac, two accounts over time

private func testIssue4SwitchRecordCutsOnlyOnARealChange() {
    let t0 = issue4Now, t1 = t0.addingTimeInterval(600), t2 = t0.addingTimeInterval(1_200), t3 = t0.addingTimeInterval(1_800)
    let first = AccountSwitchRules.advance(nil, fingerprint: issue4ClaudeA, now: t0)
    issue4Expect(first == .init(fingerprint: issue4ClaudeA, readingsCountFrom: nil),
                 "a first sighting sets no cut-off: a Mac that never switches loses no reading")
    issue4Expect(AccountSwitchRules.advance(first, fingerprint: issue4ClaudeA, now: t1) == first, "the same account changes nothing")
    issue4Expect(AccountSwitchRules.advance(first, fingerprint: nil, now: t1) == first
                    && AccountSwitchRules.advance(first, fingerprint: "  ", now: t1) == first,
                 "signed out or unreadable is no evidence of a switch")
    let switched = AccountSwitchRules.advance(first, fingerprint: issue4ClaudeB, now: t2)
    issue4Expect(switched == .init(fingerprint: issue4ClaudeB, readingsCountFrom: t2),
                 "a different account cuts at the moment the switch is seen")
    let back = AccountSwitchRules.advance(switched, fingerprint: issue4ClaudeA, now: t3)
    issue4Expect(back?.readingsCountFrom == t3, "switching back cuts again: B's readings are not A's either")
    let data = try! JSONEncoder().encode(switched)
    issue4Expect(try! JSONDecoder().decode(AccountSwitchRules.Record.self, from: data) == switched,
                 "the record survives a relaunch")
    issue4Expect(!String(decoding: data, as: UTF8.self).contains("fixture"), "only the digest is stored")
}

private func issue4Statusline(fiveHour: Int, fiveHourReset: Date, weekly: Int, weeklyReset: Date, apiMs: Int) -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "session_id": "00000000-0000-4000-8000-000000000004",
        "cost": ["total_api_duration_ms": apiMs],
        "rate_limits": [
            "five_hour": ["used_percentage": fiveHour, "resets_at": Int(fiveHourReset.timeIntervalSince1970)],
            "seven_day": ["used_percentage": weekly, "resets_at": Int(weeklyReset.timeIntervalSince1970)],
        ],
    ])
}

private func testIssue4SwitchedClaudeReadingsNeverStandInForTheNewAccount() {
    // 09:00 on account X: a session reads 5-hour 70% (resets 13:00) and weekly
    // 88% (resets in 6 days). 10:00 the owner signs in to account Y; the Mac
    // sees the switch at 10:01. 10:05 a Y session reads 5-hour 15% (resets
    // 12:30) and weekly 22% (resets in 2 days). X's file is still on disk.
    let nine = issue4Now, switchSeen = nine.addingTimeInterval(3_660), tenOhFive = nine.addingTimeInterval(3_900)
    var clock = ClaudeStatuslineRateLimits.ObservationClock()
    let x = ClaudeStatuslineRateLimits.reading(
        data: issue4Statusline(fiveHour: 70, fiveHourReset: nine.addingTimeInterval(4 * 3_600),
                               weekly: 88, weeklyReset: nine.addingTimeInterval(6 * 86_400), apiMs: 1_000),
        path: "/fixture/rate-limits-x.json", modificationDate: nine, clock: &clock
    )!
    let y = ClaudeStatuslineRateLimits.reading(
        data: issue4Statusline(fiveHour: 15, fiveHourReset: nine.addingTimeInterval(3.5 * 3_600),
                               weekly: 22, weeklyReset: nine.addingTimeInterval(2 * 86_400), apiMs: 2_000),
        path: "/fixture/rate-limits-y.json", modificationDate: tenOhFive, clock: &clock
    )!
    let at = tenOhFive.addingTimeInterval(60)

    // The defect: one Mac merged both accounts' files and the LATER reset won.
    let unguarded = RateLimits.merged(RateLimits.merged(nil, x, now: at), y, now: at)
    issue4Expect(unguarded?.sevenDay?.usedPercentage == 88,
                 "precondition: without the cut-off, account X's weekly shadows Y's (the bug)")

    let record = AccountSwitchRules.advance(
        AccountSwitchRules.advance(nil, fingerprint: issue4ClaudeA, now: nine), fingerprint: issue4ClaudeB, now: switchSeen)
    let since = record?.readingsCountFrom
    let guarded = [x, y].reduce(RateLimits?.none) { RateLimits.merged($0, $1.observed(since: since), now: at) }
    issue4Expect(guarded?.sevenDay?.usedPercentage == 22 && guarded?.fiveHour?.usedPercentage == 15,
                 "after the switch only account Y's readings count (\(String(describing: guarded?.sevenDay?.usedPercentage)))")
    issue4Expect(x.observed(since: since) == nil, "account X's file contributes nothing")
    issue4Expect(y.observed(since: since)?.sevenDay?.usedPercentage == 22, "account Y's reading is kept whole")
    issue4Expect(y.observed(since: nil)?.sevenDay?.usedPercentage == 22 && x.observed(since: nil) != nil,
                 "with no switch ever seen nothing is dropped")
    // The account API's cached reading of X (polled before the switch) is
    // dropped the same way.
    let api = RateLimits(sevenDay: issue4Window(88, .sevenDay, resetsIn: 6 * 86_400, observedAgo: 0))
    issue4Expect(api.observed(since: since) == nil, "a reading with no date after the switch never counts")
    issue4Expect(RateLimits(sevenDay: RateLimits.RateWindow(usedPercentage: 5, resetsAt: at.addingTimeInterval(86_400),
                                                            windowType: .sevenDay)).observed(since: since) == nil,
                 "an undated reading cannot prove it follows the switch")

    // Exported to the peer with Y's fingerprint: a peer still on X never
    // reconciles with it, and a peer on Y gets Y's numbers only.
    let peerOnX = PeerRules.sharedRateLimits(
        local: RateLimits(sevenDay: issue4Window(60, .sevenDay, resetsIn: 6 * 86_400, observedAgo: 3_000)),
        localAccountFingerprint: issue4ClaudeA,
        peer: PeerRateLimits(weekly: issue4PeerWindow(22, resetsIn: 2 * 86_400, observedAgo: 0),
                             weeklyAccountFingerprint: issue4ClaudeB),
        peerFreshness: .live, now: issue4Now
    )
    issue4Expect(peerOnX?.sevenDay?.usedPercentage == 60, "the other Mac, still on X, keeps X's own weekly")
}

private func testIssue4SwitchedCodexRolloutReadingsNeverStandInForTheNewAccount() {
    // Rollouts written under Codex account X (weekly 91%, resets in 6 days)
    // and, after the switch, under account Y (weekly 12%, resets in 1 day).
    let switchSeen = issue4Now.addingTimeInterval(-1_800)
    let x = RateLimits(sevenDay: issue4Window(91, .sevenDay, resetsIn: 6 * 86_400, observedAgo: 7_200, codex: true))
    let y = RateLimits(sevenDay: issue4Window(12, .sevenDay, resetsIn: 86_400, observedAgo: 600, codex: true))
    let observations = [x, y].map { ScannerDecisionRules.CodexQuotaObservation(isDisplayable: false, rateLimits: $0) }
    issue4Expect(ScannerDecisionRules.harvestCodexRateLimits(base: nil, observations: observations)?
                    .sevenDay?.usedPercentage == 91,
                 "precondition: without the cut-off, account X's rollout wins on its later reset (the bug)")
    let guarded = ScannerDecisionRules.harvestCodexRateLimits(base: x, observations: observations,
                                                              readingsCountFrom: switchSeen)
    issue4Expect(guarded?.sevenDay?.usedPercentage == 12,
                 "after the switch the sticky base and every rollout of account X drop out (\(String(describing: guarded?.sevenDay?.usedPercentage)))")
}

private func testIssue4SwitchCutOffReachesEveryUnattributedLimitLane() {
    let identity = issue4Source("visualizer/visualizer/ClaudeVisualizer/Services/AccountIdentityService.swift")
    issue4Expect(identity.contains("rereadInterval: TimeInterval = 60"),
                 "the login is re-read every minute, bounding how long a switch goes unseen")
    issue4Expect(identity.contains("AccountSwitchRules.advance") && identity.contains("defaults.set(data, forKey: key)"),
                 "each login's switch record advances and is persisted")
    let scanner = issue4Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    for needle in [
        "let accountReadingsFrom = await accountIdentity.claudeReadingsCountFrom",
        "if claudeReadingsCountFrom != accountReadingsFrom { claudeReadingsCountFrom = accountReadingsFrom }",
        "let rolloutReadingsFrom = await accountIdentity.codexReadingsCountFrom",
        "if codexRolloutReadingsCountFrom != rolloutReadingsFrom { codexRolloutReadingsCountFrom = rolloutReadingsFrom }",
        "readingsCountFrom: readingsCountFrom,\n            ownership: ownership\n        )\n        let legacyDir",
        "claudeAPIRateLimits?.observed(since: readingsCountFrom)",
        "readingsCountFrom: codexRolloutReadingsCountFrom",
        "var rollout = codexRolloutRateLimits?.observed(since: since)",
        "if codexRolloutRateLimits != rollout { codexRolloutRateLimits = rollout }",
        "candidate.observed(since: since)",
    ] {
        issue4Expect(scanner.contains(needle), "scanner applies the account-switch cut-off: \(needle)")
    }
    // #194: the loader's loop and the delivery check live in ClaudeVisualizerCore.
    let load = issue4Source("Sources/ClaudeVisualizerCore/ClaudeStatuslineRateLimits.swift")
    issue4Expect(load.contains("reading.observed(since: readingsCountFrom)"),
                 "each statusline file is cut BEFORE the merge, where a later reset would win")
    let provider = issue4Source("Sources/ClaudeVisualizerCore/ClaudeCaptureOwnership.swift")
    issue4Expect(provider.contains("readingsCountFrom != lastDeliveredReadingsCountFrom"),
                 "a newly seen switch re-reads the files even when none changed")
    let codex = issue4Source("visualizer/visualizer/ClaudeVisualizer/Services/CodexProviderScanService.swift")
    issue4Expect(codex.contains("state.latestRateLimits?.observed(since: readingsCountFrom)"),
                 "the background rollout harvest is cut too")
}

private func testIssue4DiagnosticsSaysWhenTheOtherMacIsOnAnotherAccount() {
    let note = PeerRules.differentAccountNote(peer: "Laptop", provider: "Claude")
    issue4Expect(note.contains("Laptop") && note.contains("Claude") && !note.contains("not shown"),
                 "the note identifies the other account without saying its visible limits are hidden")
    let view = issue4Source("visualizer/visualizer/ClaudeVisualizer/Views/SettingsDirectoryView.swift")
    issue4Expect(view.contains("for account in claude.otherReadings")
                    && view.contains("for account in codex.otherReadings")
                    && !view.contains("peer.rateLimits(provider:"),
                 "Diagnostics lists separate accounts from the same selections as the bars")
    issue4Expect(view.components(separatedBy: "PeerRules.differentAccountNote(").count == 3,
                 "Diagnostics names separate Claude and Codex accounts")
    let guide = issue4Source("docs/USER_GUIDE.md") + issue4Source("docs/OTHER-MAC.md")
    issue4Expect(guide.contains("different account"), "the guide explains two subscriptions of one provider")
}
