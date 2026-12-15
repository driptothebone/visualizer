import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// No live scanner, settings store, provider services or authentication.
final class ProviderSettingsTests: XCTestCase {
    private func accounts(_ state: ProviderDirectory.State) -> [ProviderAccountPresentation] {
        ProviderDirectory.macAccounts(claude: state, codex: state, glm: state, kimi: state,
                                     nous: state, deepSeek: state, openRouter: state)
            .map { ProviderAccountPresentation(account: $0) }
    }

    func testOnlyFiveRowsNavigateAndEachNamesItsSource() {
        let rows = accounts(.unknown)
        XCTAssertEqual(rows.map(\.account.feature), ProviderDirectory.Feature.allCases)
        XCTAssertEqual(rows.map(\.page), [nil, nil, .glm, .kimi, .nous, .deepSeek, .openRouter])
        XCTAssertEqual(rows.map(\.source), [
            "Claude Code sign-in", "Sign-in managed by Codex, Hermes or OpenCode",
            "OpenCode key · experimental", "OpenCode key", "Separate Hermes sign-in for visualizer",
            "Optional API key in Keychain", "Optional management key in Keychain"
        ])
        XCTAssertTrue(rows.allSatisfy { $0.status.tone == .off })
        XCTAssertEqual(rows[4].status.text, "Not checked yet")
        XCTAssertTrue(rows[4].guidance?.contains("Check now") == true)
        XCTAssertFalse(rows.contains { $0.guidance?.contains("Sign in") == true })
    }

    func testRecoveryDependsOnTheVerdictAndTheOwner() {
        let required = accounts(.authenticationRequired)
        XCTAssertEqual(required[0].guidance, "Sign in again in Claude Code.")
        XCTAssertTrue(required[1].guidance?.contains("tool that manages") == true)
        for index in [2, 3] {
            XCTAssertEqual(required[index].guidance, "Check the plan key in OpenCode.")
            XCTAssertEqual(accounts(.disabled)[index].status.text, "Disabled")
            XCTAssertEqual(accounts(.observed)[index].status.text, "Limits read")
            XCTAssertEqual(accounts(.stale)[index].status.tone, .warning)
            XCTAssertEqual(accounts(.unsupported)[index].status.text, "Not supported")
        }
        XCTAssertEqual(accounts(.signedOut)[4].status.text, "Not signed in")
        XCTAssertEqual(accounts(.signedIn)[4].status.tone, .good)
        XCTAssertEqual(accounts(.expired)[4].status.tone, .problem)
        XCTAssertTrue(accounts(.expired)[4].guidance?.contains("browser") == true)
        let unavailable = accounts(.unavailable)
        for index in [0, 1, 2, 3] {
            XCTAssertEqual(unavailable[index].status.tone, .warning)
            XCTAssertFalse(unavailable[index].guidance?.contains("Sign in") == true)
        }
        for index in [5, 6] {
            XCTAssertEqual(accounts(.missing)[index].status, SettingsStatus(text: "No key saved", tone: .off))
            var stored = accounts(.stored)[index]
            XCTAssertEqual(stored.status, SettingsStatus(text: "Key saved", tone: .off))
            stored.readFailed = true
            XCTAssertEqual(stored.status.text, "Read failed")
            stored.checking = true
            XCTAssertEqual(stored.status.text, "Checking…")
            XCTAssertNil(stored.guidance)
            XCTAssertEqual(unavailable[index].status.text, "Key can't be read")
            XCTAssertTrue(unavailable[index].guidance?.contains("Keychain Access") == true)
            XCTAssertTrue(unavailable[index].guidance?.contains("Retry in Providers") == true)
            XCTAssertFalse(unavailable[index].guidance?.contains("Refresh") == true)
        }
    }

    func testAccountCopyUsesBothLanguageTables() throws {
        let bundle = VisualizerLocalization.bundle
        let french = try XCTUnwrap(Bundle(path: try XCTUnwrap(bundle.path(forResource: "fr", ofType: "lproj"))))
        let english = try XCTUnwrap(Bundle(path: try XCTUnwrap(bundle.path(forResource: "en", ofType: "lproj"))))
        let states: [ProviderDirectory.State] = [.unknown, .unsupported, .disabled, .missing, .unavailable,
            .stored, .signedIn, .signedOut, .expired, .authenticationRequired, .observed, .stale]
        var copy = Set(["Local activity", "Account readings", "Recorded backend", "Last known balance",
                        GLMQuotaDisclosure.activation, KimiQuotaDisclosure.activation] + BalanceKeyRetryTests.overviewCopy)
        for index in [5, 6] {
            for state in [ProviderDirectory.State.unavailable, .missing, .stored] {
                for failed in [false, true] {
                    var row = accounts(state)[index]
                    row.retried = true
                    row.readFailed = failed && state == .stored
                    copy.insert(row.status.text)
                    if let guidance = row.guidance { copy.insert(guidance) }
                }
            }
        }
        for row in states.flatMap({ accounts($0) }) {
            copy.insert(row.title)
            copy.insert(row.source)
            copy.insert(row.status.text)
            if let guidance = row.guidance { copy.insert(guidance) }
        }
        for key in copy where key != "Nous Portal" {
            XCTAssertEqual(english.localizedString(forKey: key, value: "missing", table: nil), key)
            XCTAssertNotEqual(VisualizerLocalization.text(key, bundle: french), key, key)
        }
    }

    @MainActor
    private func overview(_ observations: [ProviderDirectory.Observation],
                          coverage: ProviderDirectory.Coverage = .available,
                          nous: ProviderDirectory.State = .unknown) -> ProviderDirectoryView {
        let directory = ProviderDirectoryResult(coverage: coverage, observations: observations,
            accounts: ProviderDirectory.macAccounts(claude: .observed, codex: .authenticationRequired,
                glm: .disabled, kimi: .stale, nous: nous, deepSeek: .stored, openRouter: .unavailable))
        return ProviderDirectoryView(directory: directory, accounts: directory.accounts.map {
            ProviderAccountPresentation(account: $0)
        }) { _ in XCTFail("Rendering must not open a detail page") }
    }

    @MainActor
    func testActivityCoverageHasDistinctMessages() {
        XCTAssertEqual(overview([]).activityNote, "No local sessions observed.")
        XCTAssertEqual(overview([], coverage: .unavailable).activityNote, "Local activity is unavailable.")
        XCTAssertEqual(overview([], coverage: .partial).activityNote, "Some activity may be missing or out of date.")
        XCTAssertNil(overview([.init(tool: .opencode, recordedBackend: nil)]).activityNote)
    }

    @MainActor
    func testDirectoryRendersOnlySafeActivityAndRespondsToAccountStateInBothThemes() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let defaults = isolatedDefaults("provider-settings")
        func observations(_ id: String?) -> [ProviderDirectory.Observation] {
            [.init(tool: .opencode, recordedBackend: "openrouter"),
             .init(tool: .opencode, recordedBackend: "openrouter"),
             .init(tool: .opencode, recordedBackend: id),
             .init(tool: .codex, recordedBackend: nil)]
        }
        // Match AppKit and SwiftUI so a dark host cannot draw white text on a white fixture.
        let appearances: [(VisualTheme, ColorScheme)] = [
            (.standard, .light), (.standard, .dark), (.retro, .dark)
        ]
        for (theme, scheme) in appearances {
            let context = "\(theme.rawValue) \(scheme)"
            func render(_ directory: ProviderDirectoryView) throws -> Data {
                let view = directory
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                    .environment(\.colorScheme, scheme)
                    .defaultAppStorage(defaults)
                    .frame(width: 420)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(scheme == .light ? Color.white : Color.black)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 420, height: 800),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.contentView = nil; window.close() }
                window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let size = host.fittingSize
                XCTAssertEqual(size.width, 420, accuracy: 1)
                XCTAssertGreaterThan(size.height, 250)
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
                return pixels
            }
            let baseline = try render(overview(observations(nil)))
            XCTAssertEqual(try render(overview(observations("unrecognized-route"))), baseline, context)
            XCTAssertNotEqual(try render(overview(observations("openai"))), baseline, context)
            XCTAssertNotEqual(try render(overview(observations(nil), nous: .expired)), baseline, context)
            XCTAssertNotEqual(try render(overview([])), try render(overview([], coverage: .unavailable)), context)
        }
    }
}
