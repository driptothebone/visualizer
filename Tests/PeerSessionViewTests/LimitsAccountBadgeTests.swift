import XCTest
import ClaudeVisualizerCore

/// #115: a subscription limit belongs to the account, not to the Mac that
/// read it. Core-only (no app import), so it also runs outside the app target.
final class LimitsAccountBadgeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func local(weekly percent: Int, observedAgo: TimeInterval, fiveHour: Int? = nil) -> RateLimits {
        RateLimits(
            fiveHour: fiveHour.map { .init(usedPercentage: $0, resetsAt: now.addingTimeInterval(7200), windowType: .fiveHour,
                                          canBeStaleImmediatelyAfterReset: false, observedAt: now.addingTimeInterval(-observedAgo),
                                          maximumObservationAge: 600) },
            sevenDay: .init(usedPercentage: percent, resetsAt: now.addingTimeInterval(4 * 86400), windowType: .sevenDay,
                            canBeStaleImmediatelyAfterReset: false, observedAt: now.addingTimeInterval(-observedAgo)))
    }

    private func peer(weekly percent: Int, observedAgo: TimeInterval, account: String?, fiveHour: Int? = nil) -> PeerRateLimits {
        PeerRateLimits(
            fiveHour: fiveHour.map { .init(usagePercent: $0, reportedPercent: $0, resetsAt: now.addingTimeInterval(7200),
                                          observedAt: now.addingTimeInterval(-observedAgo), isStale: false) },
            weekly: .init(usagePercent: percent, reportedPercent: percent, resetsAt: now.addingTimeInterval(4 * 86400),
                          observedAt: now.addingTimeInterval(-observedAgo), isStale: false),
            fableWeekly: nil,
            weeklyAccountFingerprint: account)
    }

    /// The reported case: both Macs read Claude weekly 30% (Codex 35%) of one
    /// account; one Mac polled 7 s after the other. Whichever side is newer,
    /// the value is shown once, with no machine badge.
    func testSameAccountReconcileHasNoMachineBadgeWhicheverSideIsNewer() {
        for (localAgo, peerAgo) in [(TimeInterval(7), TimeInterval(0)), (0, 7)] {
            for percent in [30, 35] {
                let selection = PeerRules.sharedQuotaSelection(
                    local: local(weekly: percent, observedAgo: localAgo, fiveHour: 12), localAccountFingerprint: "account-a",
                    peer: peer(weekly: percent, observedAgo: peerAgo, account: "account-a", fiveHour: 12),
                    peerFreshness: .live, now: now)
                let label = "local \(localAgo)s, peer \(peerAgo)s, \(percent)%"
                XCTAssertNil(selection.peerAccountRateLimits, "\(label): same account carries no machine badge")
                XCTAssertEqual(selection.rateLimits?.sevenDay?.usedPercentage, percent, "\(label): the value is still shown")
                XCTAssertEqual(selection.rateLimits?.sevenDay?.observedAt, now.addingTimeInterval(-min(localAgo, peerAgo)),
                               "\(label): the newest reading still wins")
                // Provenance (Diagnostics) is unchanged: it still knows which side won.
                XCTAssertEqual(selection.peerRateLimits?.sevenDay != nil, peerAgo < localAgo, "\(label): provenance kept")
            }
        }
    }

    /// Weekly rule unchanged: an old same-account weekly reading stays current
    /// until its reset, and a newer peer reading replaces it without a badge.
    func testSameAccountWeeklyRuleUnchanged() {
        let old = local(weekly: 30, observedAgo: 3 * 86400)
        let alone = PeerRules.sharedQuotaSelection(local: old, localAccountFingerprint: "account-a",
            peer: nil, peerFreshness: .live, now: now)
        XCTAssertEqual(RateLimitDisplayValue(window: alone.rateLimits?.sevenDay, now: now).percentage, 30,
                       "last reading stays current until its reset")
        let refreshed = PeerRules.sharedQuotaSelection(local: old, localAccountFingerprint: "account-a",
            peer: peer(weekly: 31, observedAgo: 5, account: "account-a"), peerFreshness: .live, now: now)
        XCTAssertEqual(refreshed.rateLimits?.sevenDay?.usedPercentage, 31)
        XCTAssertNil(refreshed.peerAccountRateLimits)
        let olderPeer = PeerRules.sharedQuotaSelection(local: local(weekly: 30, observedAgo: 5), localAccountFingerprint: "account-a",
            peer: peer(weekly: 28, observedAgo: 3 * 86400, account: "account-a"), peerFreshness: .live, now: now)
        XCTAssertEqual(olderPeer.rateLimits?.sevenDay?.usedPercentage, 30, "an older peer weekly reading never replaces a newer one")
        XCTAssertNil(olderPeer.peerRateLimits)
    }

    /// A reading of an account this Mac does not have keeps its badge.
    func testPeerOnlyAccountKeepsItsBadge() {
        let adopted = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: nil,
            peer: peer(weekly: 35, observedAgo: 5, account: "account-b"), peerFreshness: .live, now: now)
        XCTAssertEqual(adopted.peerAccountRateLimits?.sevenDay?.usedPercentage, 35, "another machine's account keeps the badge")
        XCTAssertEqual(adopted.rateLimits?.sevenDay?.usedPercentage, 35)
        let unproven = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: nil,
            peer: peer(weekly: 35, observedAgo: 5, account: nil), peerFreshness: .live, now: now)
        XCTAssertNotNil(unproven.peerAccountRateLimits, "an unknown peer account is never claimed as this Mac's")
    }

    /// Unchanged: a different or unproven account never overrides local
    /// limits, and nothing then claims a machine badge on this Mac's value.
    func testDifferentOrUnknownAccountLeavesLocalLimitsUnbadged() {
        for account in ["account-b", nil] as [String?] {
            let selection = PeerRules.sharedQuotaSelection(local: local(weekly: 30, observedAgo: 60), localAccountFingerprint: "account-a",
                peer: peer(weekly: 70, observedAgo: 0, account: account), peerFreshness: .live, now: now)
            XCTAssertEqual(selection.rateLimits?.sevenDay?.usedPercentage, 30, "\(account ?? "unknown"): local limits stay")
            XCTAssertNil(selection.peerRateLimits)
            XCTAssertNil(selection.peerAccountRateLimits)
        }
    }

    func testBadgeIsWordedAsTheMachinesAccount() {
        let label = PeerRules.peerAccountLabel("MacBook")
        XCTAssertTrue(label.contains("MacBook"))
        XCTAssertNotEqual(label, "MacBook", "never the bare machine name, which reads as sessions")
        XCTAssertEqual(label, VisualizerLocalization.format("%@'s account", "MacBook"))
        XCTAssertNotEqual(VisualizerLocalization.text("%@'s account"), "", "the copy is in the table")
    }

    // MARK: Codex accounts (one row per account/window)

    private func candidate(account: String, label: String, source: String, percent: Int, ago: TimeInterval,
                           window: String = "weekly") -> QuotaAccountProjection.Candidate {
        .init(account: account, label: label, source: source, percentage: percent, observedAt: now.addingTimeInterval(-ago),
              resetsAt: now.addingTimeInterval(window == "weekly" ? 4 * 86400 : 7200), windowID: window,
              duration: window == "weekly" ? 604800 : 18000, currentReadSucceeded: true, maximumAge: 900)
    }

    func testCodexSameAccountPeerRowIsThisMacsAccount() {
        let mine = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-a")!
        let wire = NetworkStateProjection.accountPseudonym(mine)
        let peerAccount = PeerRules.peerAccountLabel("MacBook")
        let label = QuotaAccountProjection.peerCandidateLabel(account: wire, localAccounts: [mine],
            localLabels: [:], localFallback: "Codex", peerAccountLabel: peerAccount)
        XCTAssertEqual(label, "Codex", "a same-account row keeps this Mac's own name")
        let values = QuotaAccountProjection.select([
            candidate(account: mine, label: "Codex", source: "rollout", percent: 35, ago: 7),
            candidate(account: wire, label: label, source: "peer", percent: 35, ago: 0),
        ], now: now)
        XCTAssertEqual(values.count, 1, "one account, one row")
        XCTAssertEqual(values.first?.source, "peer", "the newest reading still wins")
        XCTAssertEqual(values.first?.label, "Codex")
        XCTAssertFalse(QuotaAccountProjection.isPeerOnlyAccount(values[0], localAccounts: [mine]), "no machine badge")
        XCTAssertFalse(QuotaAccountProjection.isPeerOnlyAccount(values[0], localAccounts: [wire]), "pseudonyms match too")
    }

    /// Review pass 1: the heading badge follows the rows actually rendered.
    /// Local A five-hour 12% is visible; peer-only B weekly is the case under test.
    private func headingBadge(peerWeekly percent: Int, peerAgo: TimeInterval = 0, showFiveHour: Bool = true,
                              showWeekly: Bool, peerWindow: String = "weekly") -> (badge: Bool, rows: [String]) {
        let mine = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-a")!
        let theirs = NetworkStateProjection.accountPseudonym(AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-b")!)
        let peerAccount = PeerRules.peerAccountLabel("MacBook")
        let values = QuotaAccountProjection.select([
            candidate(account: mine, label: "Codex", source: "rollout", percent: 12, ago: 7, window: "fiveHour"),
            candidate(account: theirs, label: peerAccount, source: "peer", percent: percent, ago: peerAgo, window: peerWindow),
        ], now: now)
        let selection = RateLimitRowVisibility.Decision(showFiveHour: showFiveHour, showWeekly: showWeekly)
        let rows = values.filter { QuotaAccountProjection.isVisible($0, selection: selection, now: now) }.map(\.label)
        let badge = QuotaAccountProjection.displaysPeerOnlyAccount(values, localAccounts: [mine], selection: selection, now: now)
        return (badge, rows)
    }

    func testHeadingBadgeIgnoresHiddenPeerOnlyRow() {
        let result = headingBadge(peerWeekly: 35, showWeekly: false)
        XCTAssertEqual(result.rows, ["Codex"], "only the local five-hour row is rendered")
        XCTAssertFalse(result.badge, "a hidden peer-only row names no machine")
    }

    func testHeadingBadgeAppearsWhenPeerOnlyRowIsVisible() {
        let result = headingBadge(peerWeekly: 35, showWeekly: true)
        XCTAssertEqual(result.rows.count, 2)
        XCTAssertTrue(result.badge)
        // The peer-only five-hour window follows the five-hour switch.
        XCTAssertFalse(headingBadge(peerWeekly: 35, showFiveHour: false, showWeekly: true, peerWindow: "fiveHour").badge,
                       "peer-only five-hour hidden")
        XCTAssertTrue(headingBadge(peerWeekly: 35, showFiveHour: true, showWeekly: false, peerWindow: "fiveHour").badge,
                      "peer-only five-hour shown")
    }

    func testHeadingBadgeFollowsAlertFloorForceShow() {
        let atFloor = headingBadge(peerWeekly: RateLimitRowVisibility.alertFloorPercent, showWeekly: false)
        XCTAssertEqual(atFloor.rows.count, 2, "an at-limit row is force-shown even when hidden")
        XCTAssertTrue(atFloor.badge)
        let forced = headingBadge(peerWeekly: 85, showWeekly: false)
        XCTAssertEqual(forced.rows.count, 2)
        XCTAssertTrue(forced.badge, "force-shown 85% peer-only row carries the badge")
        let belowFloor = headingBadge(peerWeekly: RateLimitRowVisibility.alertFloorPercent - 1, showWeekly: false)
        XCTAssertFalse(belowFloor.badge)
        // Weekly rule unchanged: an old weekly reading stays current until its reset, so it is still force-shown.
        XCTAssertTrue(headingBadge(peerWeekly: 85, peerAgo: 3 * 86400, showWeekly: false).badge)
        // A retained (not current) five-hour reading is never force-shown.
        let retained = headingBadge(peerWeekly: 85, peerAgo: 3 * 86400, showFiveHour: false, showWeekly: false, peerWindow: "fiveHour")
        XCTAssertFalse(retained.badge, "a non-current reading is not force-shown, so no badge")
    }

    func testHeadingBadgeSameAccountStaysUnbadgedWhateverIsVisible() {
        let mine = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-a")!
        let wire = NetworkStateProjection.accountPseudonym(mine)
        let values = QuotaAccountProjection.select([
            candidate(account: mine, label: "Codex", source: "rollout", percent: 90, ago: 7),
            candidate(account: wire, label: "Codex", source: "peer", percent: 90, ago: 0),
        ], now: now)
        for (five, weekly) in [(true, true), (false, false), (true, false)] {
            let selection = RateLimitRowVisibility.Decision(showFiveHour: five, showWeekly: weekly)
            XCTAssertFalse(QuotaAccountProjection.displaysPeerOnlyAccount(values, localAccounts: [mine], selection: selection, now: now))
        }
    }

    func testCodexOtherAccountRowKeepsBadgeAndAccountWording() {
        let mine = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-a")!
        let theirs = NetworkStateProjection.accountPseudonym(AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-b")!)
        let peerAccount = PeerRules.peerAccountLabel("MacBook")
        let label = QuotaAccountProjection.peerCandidateLabel(account: theirs, localAccounts: [mine],
            localLabels: [:], localFallback: "Codex", peerAccountLabel: peerAccount)
        XCTAssertEqual(label, peerAccount)
        let values = QuotaAccountProjection.select([
            candidate(account: mine, label: "Codex", source: "rollout", percent: 35, ago: 7),
            candidate(account: theirs, label: label, source: "peer", percent: 60, ago: 0),
        ], now: now)
        XCTAssertEqual(values.count, 2, "two accounts are never merged")
        let other = values.first { $0.source == "peer" }
        XCTAssertEqual(other?.label, peerAccount)
        XCTAssertTrue(other.map { QuotaAccountProjection.isPeerOnlyAccount($0, localAccounts: [mine]) } ?? false)
        let own = values.first { $0.source == "rollout" }
        XCTAssertFalse(own.map { QuotaAccountProjection.isPeerOnlyAccount($0, localAccounts: [mine]) } ?? true)
        XCTAssertTrue(QuotaAccountProjection.isPeerOnlyAccount(values.first { $0.source == "peer" }!, localAccounts: []),
                      "with no account here, the peer's account is the other machine's")
    }
}
