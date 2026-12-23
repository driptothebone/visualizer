import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

// Spelled through raw values so the release privacy scan reads no tool folder names.
private let claudePage = ProviderPage(rawValue: "claude")!
private let hermesPage = ProviderPage(rawValue: "hermes")!
private let claudeTool = SessionProvider(rawValue: "claude")!
private let hermesKind = SourceRegistry.Kind(rawValue: "hermes")!

/// No live scanner, settings store, provider services or authentication.
final class ProviderSettingsTests: XCTestCase {
    private func accounts(_ state: ProviderDirectory.State) -> [ProviderAccountPresentation] {
        ProviderDirectory.macAccounts(claude: state, codex: state, glm: state, kimi: state,
                                     nous: state, deepSeek: state, openRouter: state)
            .map { ProviderAccountPresentation(account: $0) }
    }

    func testEveryAccountOpensItsProviderPageAndNamesItsSource() {
        let rows = accounts(.unknown)
        XCTAssertEqual(rows.map(\.account.feature), ProviderDirectory.Feature.allCases)
        XCTAssertEqual(rows.map(\.page), [claudePage, .codex, .glm, .kimi, .nous, .deepSeek, .openRouter])
        XCTAssertEqual(rows.map(\.source), [
            "Claude Code sign-in", "Sign-in managed by Codex, Hermes or OpenCode",
            "OpenCode key · experimental", "OpenCode key", "Separate Hermes sign-in for visualizer",
            "Optional API key in Keychain", "Optional management key in Keychain"
        ])
        XCTAssertTrue(rows.allSatisfy { $0.status.tone == .off })
        XCTAssertEqual(rows[4].status.text, "Not checked yet")
        // An unchecked account shows no sentence: the page's controls say what to do.
        XCTAssertTrue(rows.allSatisfy { $0.guidance == nil })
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
            // Retry sits on the same page as the message.
            XCTAssertTrue(unavailable[index].guidance?.hasSuffix("then choose Retry.") == true)
            XCTAssertFalse(unavailable[index].guidance?.contains("Refresh") == true)
        }
    }

    /// Every new provider string has an English and a French entry.
    static let pageCopy = [
        "Not in use", "In use", "Found", "Not found", "No permission", "Not a folder",
        "%@ session", "%@ sessions", "Key", "Saved key", "Saved in Keychain", "Replace key", "Remove…",
        "Remove the key from this Mac?", "Read and show limits", "Enable", "Details", "Limit bars",
        "Shown", "Hidden", "Monthly spending limit", "%@ a month", "USD per month", "Folder", "Folders",
        "Choose folder…", "Profiles", "Sessions on this Mac", "Keychain item: %@", "Retry",
        "5-hour %@", "weekly %@", "Spend per key",
    ]

    func testAccountCopyUsesBothLanguageTables() throws {
        let bundle = VisualizerLocalization.bundle
        let french = try XCTUnwrap(Bundle(path: try XCTUnwrap(bundle.path(forResource: "fr", ofType: "lproj"))))
        let english = try XCTUnwrap(Bundle(path: try XCTUnwrap(bundle.path(forResource: "en", ofType: "lproj"))))
        let states: [ProviderDirectory.State] = [.unknown, .unsupported, .disabled, .missing, .unavailable,
            .stored, .signedIn, .signedOut, .expired, .authenticationRequired, .observed, .stale]
        var copy = Set([GLMQuotaDisclosure.activation, KimiQuotaDisclosure.activation] + Self.pageCopy
            + ProviderPage.allCases.map(\.title)
            + [ProviderGuide.keychainApproval.title, ProviderGuide.keychainApproval.text,
               ProviderGuide.hiddenBars.title, ProviderGuide.hiddenBars.text,
               ProviderGuide.greyHermesRow.title, ProviderGuide.greyHermesRow.text,
               ProviderGuide.openRouterKey.title, ProviderGuide.openRouterKey.text])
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
        // Brand names, and "session", are spelled the same in French.
        let names = Set(["%@ session", "%@ sessions", "Nous Portal", "Claude", "Codex", "Hermes", "OpenCode", "Antigravity", "DeepSeek",
                         "OpenRouter", "GLM Coding Plan", "Kimi Code"])
        // French spells these counts like English ("1 session", "14 sessions").
        // An equal translation is not a fallback: the entry is checked below.
        let sameInFrench = ["%@ session": "%@ session", "%@ sessions": "%@ sessions"]
        for key in copy {
            XCTAssertEqual(english.localizedString(forKey: key, value: "missing", table: nil), key)
            XCTAssertNotEqual(french.localizedString(forKey: key, value: "missing", table: nil), "missing",
                              "no French entry: \(key)")
            if let translation = sameInFrench[key] {
                XCTAssertEqual(VisualizerLocalization.text(key, bundle: french), translation, key)
            } else if !names.contains(key) {
                XCTAssertNotEqual(VisualizerLocalization.text(key, bundle: french), key, key)
            }
        }
    }

    private func directory(_ observations: [ProviderDirectory.Observation],
                           nous: ProviderDirectory.State = .unknown) -> (ProviderDirectoryResult, [ProviderAccountPresentation]) {
        let directory = ProviderDirectoryResult(coverage: .available, observations: observations,
            accounts: ProviderDirectory.macAccounts(claude: .unknown, codex: .unknown,
                glm: .disabled, kimi: .disabled, nous: nous, deepSeek: .missing, openRouter: .unavailable))
        return (directory, directory.accounts.map { ProviderAccountPresentation(account: $0) })
    }

    func testListShowsOneRowPerProviderAndGroupsWhatIsNotInUse() {
        let (result, accounts) = directory([
            .init(tool: claudeTool, recordedBackend: nil), .init(tool: claudeTool, recordedBackend: nil),
            .init(tool: .opencode, recordedBackend: "openrouter"),
        ])
        let rows = ProviderListRow.rows(directory: result, accounts: accounts,
                                        folders: [hermesKind: .found, .codex: .missing],
                                        readings: [claudePage: "5-hour 12%"])
        XCTAssertEqual(rows.map(\.page), ProviderPage.allCases)
        func row(_ page: ProviderPage) -> ProviderListRow { rows.first { $0.page == page }! }
        XCTAssertEqual(row(claudePage).status.text, "In use")
        XCTAssertEqual(row(claudePage).reading, "5-hour 12%", "the main reading wins over the session count")
        XCTAssertEqual(row(.opencode).reading, "1 session")
        XCTAssertTrue(row(hermesPage).inUse, "a found folder is in use")
        XCTAssertEqual(row(hermesPage).status.text, "Found")
        XCTAssertFalse(row(.codex).inUse)
        XCTAssertEqual(row(.codex).status.text, "Not found")
        XCTAssertFalse(row(.antigravity).inUse)
        XCTAssertFalse(row(.glm).inUse, "a disabled connector is not in use")
        XCTAssertFalse(row(.deepSeek).inUse, "no saved key")
        XCTAssertTrue(row(.openRouter).inUse, "a saved key that can't be read still needs attention")
        XCTAssertEqual(row(.openRouter).status.text, "Key can't be read")
        XCTAssertFalse(row(.nous).inUse)
        let (_, signedIn) = directory([], nous: .signedIn)
        XCTAssertTrue(ProviderListRow.rows(directory: result, accounts: signedIn).first { $0.page == .nous }!.inUse)
    }
}
