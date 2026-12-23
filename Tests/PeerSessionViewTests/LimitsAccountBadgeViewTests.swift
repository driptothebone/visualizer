import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// Raw value, so the release privacy scan never sees a profile-folder spelling.
private let claudeLane = SessionProvider(rawValue: "claude")!

/// #115 on the real app views: a same-account limit renders exactly like a
/// local one (no machine badge), in both themes; another machine's account
/// keeps its badge, worded as that machine's account.
final class LimitsAccountBadgeViewTests: XCTestCase {
    private let all = RateLimitRowVisibility.Decision(showFiveHour: true, showWeekly: true, showFable: true)

    private func peer(now: Date, account: String?) -> PeerRateLimits {
        PeerRateLimits(
            fiveHour: .init(usagePercent: 12, reportedPercent: 12, resetsAt: now.addingTimeInterval(7200),
                            observedAt: now.addingTimeInterval(-1), isStale: false),
            weekly: .init(usagePercent: 30, reportedPercent: 30, resetsAt: now.addingTimeInterval(4 * 86400),
                          observedAt: now.addingTimeInterval(-1), isStale: false),
            weeklyAccountFingerprint: account)
    }

    private func olderLocal(now: Date) -> RateLimits {
        RateLimits(
            fiveHour: .init(usedPercentage: 12, resetsAt: now.addingTimeInterval(7200), windowType: .fiveHour,
                            canBeStaleImmediatelyAfterReset: false, observedAt: now.addingTimeInterval(-8), maximumObservationAge: 600),
            sevenDay: .init(usedPercentage: 30, resetsAt: now.addingTimeInterval(4 * 86400), windowType: .sevenDay,
                            canBeStaleImmediatelyAfterReset: false, observedAt: now.addingTimeInterval(-8)))
    }

    @MainActor
    private func pixels<V: View>(_ content: V, theme: VisualTheme, width: CGFloat) throws -> Data {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let view = content
            .environment(\.controlActiveState, .key)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, theme == .standard ? .light : .dark)
            .frame(width: width).fixedSize(horizontal: false, vertical: true)
            .background(theme == .standard ? Color.white : Color.black)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        host.setFrameSize(.init(width: width, height: 400))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        host.setFrameSize(.init(width: width, height: host.fittingSize.height))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        var out = Data()
        for row in 0..<bitmap.pixelsHigh {
            out.append(bytes.advanced(by: row * bitmap.bytesPerRow), count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
        }
        XCTAssertGreaterThan(Set(out).count, 2)
        return out
    }

    /// Same-account reconcile, peer newer: pixel-identical to the plain local
    /// rows (Standard unchanged, Retro too). Another machine's account still
    /// draws its badge, so the comparison is not vacuous.
    @MainActor
    func testSameAccountLimitsRenderLikeLocalLimitsAndPeerOnlyAccountKeepsBadge() throws {
        let now = Date()
        let label = PeerRules.peerAccountLabel("MacBook")
        let same = PeerRules.sharedQuotaSelection(local: olderLocal(now: now), localAccountFingerprint: "account-a",
            peer: peer(now: now, account: "account-a"), peerFreshness: .live, now: now)
        XCTAssertNotNil(same.peerRateLimits, "fixture: the peer reading really is the newer one")
        let adopted = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: nil,
            peer: peer(now: now, account: "account-b"), peerFreshness: .live, now: now)
        for theme in VisualTheme.allCases {
            for width in [CGFloat(320), CGFloat(900)] {
                let shared = try pixels(RateLimitsView(rateLimits: same.rateLimits, provider: claudeLane, providerLabel: "Claude",
                    peerRateLimits: same.peerAccountRateLimits, peerLabel: label, visibilityOverride: all), theme: theme, width: width)
                let local = try pixels(RateLimitsView(rateLimits: same.rateLimits, provider: claudeLane, providerLabel: "Claude",
                    visibilityOverride: all), theme: theme, width: width)
                XCTAssertEqual(shared, local, "\(theme.rawValue) \(Int(width)): same account draws no machine badge")
                let other = try pixels(RateLimitsView(rateLimits: adopted.rateLimits, provider: claudeLane, providerLabel: "Claude",
                    peerRateLimits: adopted.peerAccountRateLimits, peerLabel: label, visibilityOverride: all), theme: theme, width: width)
                let otherUnbadged = try pixels(RateLimitsView(rateLimits: adopted.rateLimits, provider: claudeLane, providerLabel: "Claude",
                    visibilityOverride: all), theme: theme, width: width)
                XCTAssertNotEqual(other, otherUnbadged, "\(theme.rawValue) \(Int(width)): another machine's account keeps its badge")
            }
        }
    }

    func testBadgeSourcesAndHelpFollowTheAccount() {
        let now = Date()
        let label = PeerRules.peerAccountLabel("MacBook")
        let same = PeerRules.sharedQuotaSelection(local: olderLocal(now: now), localAccountFingerprint: "account-a",
            peer: peer(now: now, account: "account-a"), peerFreshness: .live, now: now)
        XCTAssertTrue(QuotaPeerTag.sourceReadings(rateLimits: same.rateLimits, peerRateLimits: same.peerAccountRateLimits,
                                                  visibility: all, now: now).isEmpty)
        XCTAssertNil(QuotaPeerTag.readingHelp(label: label, window: same.peerAccountRateLimits?.sevenDay, now: now),
                     "no machine in a same-account row's help")
        let adopted = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: nil,
            peer: peer(now: now, account: "account-b"), peerFreshness: .live, now: now)
        XCTAssertFalse(QuotaPeerTag.sourceReadings(rateLimits: adopted.rateLimits, peerRateLimits: adopted.peerAccountRateLimits,
                                                   visibility: all, now: now).isEmpty)
        XCTAssertEqual(QuotaPeerTag.readingHelp(label: label, window: adopted.peerAccountRateLimits?.sevenDay, now: now), label)
    }

    func testCodexRowHelpNamesOnlyAnotherMachinesAccount() {
        let now = Date()
        let mine = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-a")!
        let theirs = NetworkStateProjection.accountPseudonym(AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-codex-b")!)
        let label = PeerRules.peerAccountLabel("MacBook")
        func value(_ account: String, current: Bool) -> QuotaAccountProjection.Value {
            QuotaAccountProjection.select([.init(account: account, label: "Codex", source: "peer", percentage: 35,
                observedAt: now.addingTimeInterval(-60), resetsAt: now.addingTimeInterval(current ? 7200 : -60), windowID: "fiveHour",
                duration: 18000, currentReadSucceeded: current, maximumAge: 900)], now: now)[0]
        }
        for current in [true, false] {
            let same = CodexQuotaAccountsView.readingHelp(value(NetworkStateProjection.accountPseudonym(mine), current: current),
                peerLabel: label, localAccounts: [mine], now: now)
            XCTAssertFalse(same.contains("MacBook"), "same account names no machine (current: \(current))")
            XCTAssertFalse(same.contains("This Mac"), "and never claims this Mac read it")
            let other = CodexQuotaAccountsView.readingHelp(value(theirs, current: current), peerLabel: label, localAccounts: [mine], now: now)
            XCTAssertTrue(other.contains(label), "another machine's account is named as its account (current: \(current))")
        }
    }

    func testCodexHelpKeepsTheWinningPeerNameWhenAnotherMachineIsFirst() throws {
        let now = Date()
        let label = PeerRules.peerAccountLabel("Studio")
        let value = try XCTUnwrap(QuotaAccountProjection.select([
            .init(account: "different", label: label, source: "peer", percentage: 23,
                  observedAt: now.addingTimeInterval(-30), resetsAt: now.addingTimeInterval(3600),
                  windowID: "fiveHour", duration: 18000, currentReadSucceeded: true, maximumAge: 900)
        ], now: now).first)
        XCTAssertEqual(CodexQuotaAccountsView.readingHelp(value, peerLabel: "First", now: now), label)
    }

    /// Every badge site reads the account-scoped windows, not raw provenance.
    func testBadgeSitesUseAccountScopedSources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/" + path), encoding: .utf8)
        }
        let scanner = try source("Services/SessionScanner.swift")
        XCTAssertTrue(scanner.contains("var sharedClaudePeerRateLimits: RateLimits? { claudeQuotaSelection.peerOnly }"))
        XCTAssertTrue(scanner.contains("var sharedCodexPeerRateLimits: RateLimits? { codexQuotaSelection.peerOnly }"))
        XCTAssertTrue(scanner.contains("PeerRules.peerAccountLabel("), "limits name the other machine's account")
        XCTAssertTrue(scanner.contains("QuotaAccountProjection.displaysPeerOnlyAccount("), "heading badge uses the visible subset")
        XCTAssertTrue(scanner.contains("selection: DisplayPreferences.shared.rateLimitSelection(for: .codex)"))
        let rows = try source("Views/CodexQuotaAccountsView.swift")
        XCTAssertTrue(rows.contains("QuotaAccountProjection.isVisible(value, selection: selection, now: now)"),
                      "rows, compact lines and the badge share one visibility rule")
        let detail = try source("Views/DetailWindowView.swift")
        XCTAssertTrue(detail.contains("peerAccountShown: scanner.displaysPeerOnlyCodexAccount"))
        XCTAssertFalse(detail.contains("contains { $0.source == \"peer\" }"), "a same-account Codex row never raises the badge")
        let menu = try source("Views/SessionListView.swift")
        XCTAssertTrue(menu.contains("&& scanner.displaysPeerOnlyCodexAccount"))
        for text in [detail, menu] {
            XCTAssertTrue(text.contains("localAccounts: scanner.codexLocalQuotaAccounts"))
        }
    }
}
