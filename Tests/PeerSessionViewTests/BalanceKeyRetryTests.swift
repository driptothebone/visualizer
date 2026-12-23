import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// #123. Synthetic presentations and readers only: no Keychain, no balance
/// service, no settings store, no installed app.
@MainActor
final class BalanceKeyRetryTests: XCTestCase {
    /// Counts calls; a refresh marks itself running like the real readers do.
    final class FakeReader: BalanceKeyRereading {
        var keyNeedsApproval: Bool
        var isRefreshing = false
        var refreshes = 0
        init(blocked: Bool, refreshing: Bool = false) {
            keyNeedsApproval = blocked
            isRefreshing = refreshing
        }
        func refresh() {
            refreshes += 1
            isRefreshing = true
        }
    }

    private func accounts(deepSeek: ProviderDirectory.State, openRouter: ProviderDirectory.State,
                          others: ProviderDirectory.State = .unavailable) -> [ProviderAccountPresentation] {
        ProviderDirectory.macAccounts(claude: others, codex: others, glm: others, kimi: others,
                                     nous: others == .unavailable ? .expired : others,
                                     deepSeek: deepSeek, openRouter: openRouter)
            .map { ProviderAccountPresentation(account: $0) }
    }

    func testOnlyBlockedOptionalBalanceKeysAreTargets() {
        XCTAssertEqual(BalanceKeyRetry.targets(accounts(deepSeek: .unavailable, openRouter: .unavailable)),
                       [.deepSeek, .openRouter])
        XCTAssertEqual(BalanceKeyRetry.targets(accounts(deepSeek: .stored, openRouter: .unavailable)), [.openRouter])
        // Tool sign-ins, OpenCode keys and Nous are never targets, whatever their state.
        for state in [ProviderDirectory.State.missing, .stored, .unknown, .disabled] {
            XCTAssertEqual(BalanceKeyRetry.targets(accounts(deepSeek: state, openRouter: state)), [], "\(state)")
        }
        var checking = accounts(deepSeek: .unavailable, openRouter: .unavailable)
        checking[5].checking = true
        XCTAssertEqual(BalanceKeyRetry.targets(checking), [.openRouter], "a running read is never retried")
        XCTAssertFalse(checking[5].canRetryKey)
    }

    func testRetryReusesEachReaderOnceAndSkipsHealthyOrRunningReaders() {
        let deepSeek = FakeReader(blocked: true)
        let openRouter = FakeReader(blocked: true)
        XCTAssertEqual(BalanceKeyRetry.run([.deepSeek, .openRouter], deepSeek: deepSeek, openRouter: openRouter),
                       [.deepSeek, .openRouter])
        XCTAssertEqual([deepSeek.refreshes, openRouter.refreshes], [1, 1])
        // A second tap while both reads run starts nothing.
        XCTAssertEqual(BalanceKeyRetry.run([.deepSeek, .openRouter], deepSeek: deepSeek, openRouter: openRouter), [])
        XCTAssertEqual([deepSeek.refreshes, openRouter.refreshes], [1, 1])

        // A stale overview asking for a healthy reader changes nothing.
        let healthy = FakeReader(blocked: false)
        let blocked = FakeReader(blocked: true)
        XCTAssertEqual(BalanceKeyRetry.run([.deepSeek, .openRouter], deepSeek: healthy, openRouter: blocked), [.openRouter])
        XCTAssertEqual([healthy.refreshes, blocked.refreshes], [0, 1])

        // Pages that are not balance keys are ignored; duplicates read once.
        let one = FakeReader(blocked: true)
        let other = FakeReader(blocked: true)
        XCTAssertEqual(BalanceKeyRetry.run([.nous, .glm, .kimi, .deepSeek, .deepSeek], deepSeek: one, openRouter: other), [.deepSeek])
        XCTAssertEqual([one.refreshes, other.refreshes], [1, 0])
    }

    func testRetryOutcomesStayDistinct() {
        func row(_ state: ProviderDirectory.State, checking: Bool = false, failed: Bool = false,
                 retried: Bool = true) -> ProviderAccountPresentation {
            var item = accounts(deepSeek: state, openRouter: state)[6]
            item.retried = retried
            item.checking = checking
            item.readFailed = failed
            return item
        }
        let cases: [(ProviderAccountPresentation, BalanceKeyRetry.Outcome?, String)] = [
            (row(.stored, checking: true), .checking, "Checking…"),
            (row(.stored), .recovered, "Key read again"),
            (row(.unavailable), .stillUnavailable, "Still can't read key"),
            (row(.missing), .missing, "No key saved"),
            (row(.stored, failed: true), .readFailed, "Read failed"),
            (row(.unavailable, retried: false), nil, "Key can't be read"),
            (row(.stored, retried: false), nil, "Key saved"),
        ]
        for (item, outcome, text) in cases {
            XCTAssertEqual(item.retryOutcome, outcome, text)
            XCTAssertEqual(item.status.text, text)
        }
        XCTAssertEqual(row(.stored).status.tone, .good)
        XCTAssertEqual(row(.unavailable).status.tone, .warning)
        XCTAssertNotEqual(row(.unavailable).guidance, row(.unavailable, retried: false).guidance)
        XCTAssertTrue(row(.missing).guidance?.contains("No saved key") == true)
        // A retry result is only ever reported for a balance key.
        var nous = accounts(deepSeek: .stored, openRouter: .stored, others: .signedIn)[4]
        nous.retried = true
        XCTAssertNil(nous.retryOutcome)
        XCTAssertFalse(nous.keyNeedsApproval)
    }

    func testCopyNeverClaimsToGrantAccessAndNamesTheKeychainItem() {
        let rows = accounts(deepSeek: .unavailable, openRouter: .unavailable)
        XCTAssertEqual(rows[5].keychainItem, DeepSeekCredentialStore.service)
        XCTAssertEqual(rows[6].keychainItem, OpenRouterManagementKeyStore.service)
        let guide = ProviderGuide.keychainApproval.text
        let all = [guide] + rows.compactMap(\.guidance)
        for text in all {
            for claim in ["grants access", "will grant", "gives access", "fixes access"] {
                XCTAssertFalse(text.lowercased().contains(claim), text)
            }
        }
        XCTAssertTrue(guide.contains("doesn't grant access") && guide.contains("add only visualizer"))
        // The refused-read error names the same recovery for both balance keys.
        for store in [DeepSeekCredentialStore.item(), OpenRouterManagementKeyStore.item()] {
            let name = (store as? LoginKeychainSecretItem)?.keyName ?? ""
            XCTAssertTrue(SecretStoreError.providerBalanceKeyNames.contains(name), name)
            XCTAssertTrue(SecretStoreError.notAllowed(keyName: name).localizedDescription.contains("Retry in Settings → Providers"))
        }
    }
}
