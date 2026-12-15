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
    /// Every new string the overview's retry group shows.
    nonisolated static let overviewCopy = [
        "Saved key access",
        "After an update, macOS can stop visualizer from reading a saved balance key until you approve it on this Mac.",
        "In Keychain Access, search for the item named below and open it. Under Access Control, add only visualizer; don't allow all applications. Save the change, then choose Retry. Retry only reads the saved key again: it doesn't grant access or change the key.",
        "Keychain item: %@", "Retry", "Retry both", "Retry both saved keys",
    ]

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
        let all = Self.overviewCopy + rows.compactMap(\.guidance)
        for text in all {
            for claim in ["grants access", "will grant", "gives access", "fixes access"] {
                XCTAssertFalse(text.lowercased().contains(claim), text)
            }
        }
        XCTAssertTrue(Self.overviewCopy.contains { $0.contains("doesn't grant access") && $0.contains("add only visualizer") })
        // The refused-read error names the same recovery for both balance keys.
        for store in [DeepSeekCredentialStore.item(), OpenRouterManagementKeyStore.item()] {
            let name = (store as? LoginKeychainSecretItem)?.keyName ?? ""
            XCTAssertTrue(SecretStoreError.providerBalanceKeyNames.contains(name), name)
            XCTAssertTrue(SecretStoreError.notAllowed(keyName: name).localizedDescription.contains("Retry in Settings → Providers"))
        }
    }

    private func overview(deepSeek: ProviderDirectory.State, openRouter: ProviderDirectory.State,
                          adjust: (inout [ProviderAccountPresentation]) -> Void = { _ in },
                          retry: @escaping ([ProviderPage]) -> Void = { _ in XCTFail("Rendering must not retry") })
        -> ProviderDirectoryView {
        let directory = ProviderDirectoryResult(coverage: .available, observations: [],
            accounts: ProviderDirectory.macAccounts(claude: .observed, codex: .signedIn, glm: .disabled,
                kimi: .disabled, nous: .signedIn, deepSeek: deepSeek, openRouter: openRouter))
        var rows = directory.accounts.map { ProviderAccountPresentation(account: $0) }
        adjust(&rows)
        return ProviderDirectoryView(directory: directory, accounts: rows, retry: retry) { _ in
            XCTFail("Rendering must not open a detail page")
        }
    }

    func testGroupAppearsOnlyForBlockedOrRetriedKeys() {
        XCTAssertTrue(overview(deepSeek: .stored, openRouter: .missing).keyRetryItems.isEmpty)
        XCTAssertEqual(overview(deepSeek: .unavailable, openRouter: .stored).keyRetryItems.map(\.page), [.deepSeek])
        let recovered = overview(deepSeek: .stored, openRouter: .stored) { $0[5].retried = true }
        XCTAssertEqual(recovered.keyRetryItems.map(\.retryOutcome), [.recovered])
    }

    /// Renders the overview with blocked, partly recovered and healthy keys in
    /// Standard light, Standard dark and Retro. Set
    /// VISUALIZER_RENDER_OUTPUT to a folder to keep the PNGs for review. For
    /// French, run the bundle with the language as a process argument:
    /// `xcrun xctest -AppleLanguages '(fr)' -XCTest <this test> <bundle>`.
    func testRetryGroupRendersInBothThemes() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let defaults = isolatedDefaults("balance-key-retry")
        let output = ProcessInfo.processInfo.environment["VISUALIZER_RENDER_OUTPUT"].map(URL.init(fileURLWithPath:))
        let language = Bundle.preferredLocalizations(from: VisualizerLocalization.bundle.localizations).first ?? "en"
        let appearances: [(VisualTheme, ColorScheme)] = [(.standard, .light), (.standard, .dark), (.retro, .dark)]
        let fixtures: [(String, ProviderDirectoryView)] = [
            ("healthy", overview(deepSeek: .stored, openRouter: .missing)),
            ("both-blocked", overview(deepSeek: .unavailable, openRouter: .unavailable)),
            ("outcomes", overview(deepSeek: .stored, openRouter: .unavailable) {
                $0[5].retried = true
                $0[6].retried = true
            }),
        ]
        for (theme, scheme) in appearances {
            var renders: [String: Data] = [:]
            for (name, fixture) in fixtures {
                let view = fixture
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                    .environment(\.colorScheme, scheme)
                    .defaultAppStorage(defaults)
                    .frame(width: 460)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(scheme == .light ? Color.white : Color.black)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 460, height: 900),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.contentView = nil; window.close() }
                window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let size = host.fittingSize
                XCTAssertEqual(size.width, 460, accuracy: 1)
                window.setContentSize(size)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let bytes = try XCTUnwrap(bitmap.bitmapData)
                var pixels = Data()
                for y in 0..<bitmap.pixelsHigh {
                    pixels.append(bytes.advanced(by: y * bitmap.bytesPerRow), count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
                }
                XCTAssertGreaterThan(Set(pixels).count, 2)
                renders[name] = pixels
                if let output {
                    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: output.appendingPathComponent("\(language)-\(theme.rawValue)-\(scheme)-\(name).png"))
                }
            }
            let context = "\(theme.rawValue) \(scheme)"
            XCTAssertNotEqual(renders["healthy"], renders["both-blocked"], context)
            XCTAssertNotEqual(renders["both-blocked"], renders["outcomes"], context)
        }
    }
}
