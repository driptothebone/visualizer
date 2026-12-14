import Foundation
import XCTest
@testable import ClaudeVisualizerCore

/// #113: `providers list` and `providers refresh` reported a saved Nous Portal
/// sign-in as plain "connected" before any reading confirmed it, while
/// Settings › Providers said "Not checked yet". The row now carries the same
/// sign-in status as Settings in JSON (`signIn`) and in the human table,
/// keeps the legacy `connected` flag as it was, and asks a person to sign in
/// only when they must.
final class NousProviderRowTests: XCTestCase {
    private let command = "Sign in from visualizer: Settings › Providers › Nous Portal."
    private let unreachable = "Couldn't reach Nous Portal. Trying again in 15 minutes."
    private let checkedAt = Date(timeIntervalSince1970: 1_790_000_000)

    private func row(_ state: NousPortalProviderRow.SignInState, refreshing: Bool = false, balance: String? = nil,
                     message: String? = nil) -> ProviderRow {
        NousPortalProviderRow.row(state: state, isRefreshing: refreshing, balanceUSD: balance,
                                  lastCheckedAt: balance == nil ? nil : checkedAt, message: message,
                                  signInCommand: command)
    }

    /// Both `providers list` and `providers refresh` print rows this way.
    private func human(_ rows: [ProviderRow], _ commandID: String) throws -> String {
        let result = ProvidersResult(providers: rows).json
        return try XCTUnwrap(VisualizerCLIRender.human(commandID: commandID, result: result,
                                                        style: VisualizerCLIRender.Style(now: checkedAt, timeZone: TimeZone(identifier: "UTC")!)))
    }

    private func statusLine(_ text: String) -> String {
        text.split(separator: "\n").map(String.init).first { $0.hasPrefix("Nous Portal") } ?? ""
    }

    private func roundTrip(_ row: ProviderRow) throws -> ProviderRow {
        let data = try JSONSerialization.data(withJSONObject: ProvidersResult(providers: [row]).json)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(ProvidersResult(json: object)?.providers.first)
    }

    func testAnUnverifiedSignInIsToldApartFromAConfirmedOne() throws {
        let unverified = row(.unknown)
        let confirmed = row(.signedIn, balance: "12.34")

        // Legacy flag unchanged for callers: both have a saved sign-in.
        XCTAssertTrue(unverified.connected)
        XCTAssertTrue(confirmed.connected)
        // The new field tells them apart.
        XCTAssertEqual(unverified.signIn, "not_checked")
        XCTAssertEqual(confirmed.signIn, "signed_in")
        XCTAssertEqual(try roundTrip(unverified).signIn, "not_checked", "JSON carries the status")
        XCTAssertEqual(try roundTrip(confirmed).signIn, "signed_in")

        for commandID in ["providers.list", "providers.refresh"] {
            let unverifiedLine = statusLine(try human([unverified], commandID))
            let confirmedLine = statusLine(try human([confirmed], commandID))
            XCTAssertTrue(unverifiedLine.contains("signed in, not checked yet"), "\(commandID): \(unverifiedLine)")
            XCTAssertFalse(unverifiedLine.contains(" connected "), "\(commandID): \(unverifiedLine)")
            XCTAssertTrue(confirmedLine.contains("connected"), "\(commandID): \(confirmedLine)")
            XCTAssertFalse(confirmedLine.contains("not checked"), "\(commandID): \(confirmedLine)")
            XCTAssertNotEqual(unverifiedLine, confirmedLine)
        }
    }

    func testAnUnavailableFirstReadingStaysUnverifiedWithoutASignInPrompt() throws {
        // The coordinator keeps `.unknown` when the first read cannot reach
        // Nous Portal; that is not a confirmation and not a reason to sign in.
        let failed = row(.unknown, message: unreachable)
        XCTAssertEqual(failed.signIn, "not_checked")
        XCTAssertTrue(failed.connected)
        XCTAssertEqual(failed.error, unreachable)
        XCTAssertNil(failed.signInCommand)
        for commandID in ["providers.list", "providers.refresh"] {
            let text = try human([failed], commandID)
            XCTAssertTrue(statusLine(text).contains("signed in, not checked yet"), text)
            XCTAssertTrue(text.contains(unreachable), text)
            XCTAssertFalse(text.contains("To connect"), "no sign-in prompt for an unfinished check:\n\(text)")
        }
    }

    func testACheckInProgressIsReportedAsChecking() throws {
        let checking = row(.unknown, refreshing: true)
        XCTAssertEqual(checking.signIn, "checking")
        XCTAssertTrue(checking.connected)
        XCTAssertNil(checking.signInCommand)
        XCTAssertTrue(statusLine(try human([checking], "providers.list")).contains("checking"))
        // A refresh of a confirmed sign-in stays confirmed, as in Settings.
        XCTAssertEqual(row(.signedIn, refreshing: true).signIn, "signed_in")
    }

    func testSignedInSignedOutAndExpiredReadings() throws {
        let signedIn = row(.signedIn, balance: "12.34")
        XCTAssertEqual(signedIn.signIn, "signed_in")
        XCTAssertTrue(signedIn.connected)
        XCTAssertNil(signedIn.signInCommand)
        XCTAssertNil(signedIn.error)
        XCTAssertEqual(signedIn.balance, [CLIAmount(currency: "USD", total: "12.34")])
        XCTAssertEqual(signedIn.lastCheckedAt, checkedAt)

        let signedOut = row(.signedOut)
        XCTAssertEqual(signedOut.signIn, "signed_out")
        XCTAssertFalse(signedOut.connected)
        XCTAssertEqual(signedOut.signInCommand, command)

        let expired = row(.expired, message: "The Nous sign-in has expired. Sign in again (Settings › Appearance › Nous Portal).")
        XCTAssertEqual(expired.signIn, "expired")
        XCTAssertFalse(expired.connected)
        XCTAssertEqual(expired.signInCommand, command)
        XCTAssertEqual(expired.error, NousPortalProviderRow.expiredMessage)

        for commandID in ["providers.list", "providers.refresh"] {
            let outText = try human([signedOut], commandID)
            XCTAssertTrue(statusLine(outText).contains("not connected"), outText)
            XCTAssertTrue(outText.contains("To connect:\n  Nous Portal: \(command)"), outText)
            let expiredText = try human([expired], commandID)
            XCTAssertTrue(statusLine(expiredText).contains("sign-in expired"), expiredText)
            XCTAssertTrue(expiredText.contains("To connect:\n  Nous Portal: \(command)"), expiredText)
        }
    }

    func testKeyRowsKeepTheirFieldsAndAnOlderAnswerStillDecodes() throws {
        let deepSeek = ProviderRow(id: "deepseek", name: "DeepSeek", connected: true, kind: "balance",
                                   balance: [CLIAmount(currency: "USD", total: "1.00")], limitsSummary: nil,
                                   lastCheckedAt: checkedAt, error: nil, signInCommand: nil)
        XCTAssertNil(deepSeek.signIn)
        XCTAssertTrue(deepSeek.json["signIn"] is NSNull, "every row has the field; key rows say null")
        XCTAssertEqual(deepSeek.statusText, "connected")
        var disconnected = deepSeek
        disconnected.connected = false
        XCTAssertEqual(disconnected.statusText, "not connected")

        // Every existing field is still there with its old type.
        let json = row(.unknown).json
        for key in ["id", "name", "kind"] { XCTAssertTrue(json[key] is String, key) }
        XCTAssertTrue(CLIFields.isBool(try XCTUnwrap(json["connected"])))
        for key in ["balance", "limitsSummary", "lastCheckedAt", "error", "signInCommand"] {
            XCTAssertNotNil(json[key], key)
        }

        // An answer without `signIn` (an older app) still decodes, and a
        // status this CLI does not know is shown rather than dropped.
        var old = json
        old.removeValue(forKey: "signIn")
        let decoded = try XCTUnwrap(ProviderRow(json: old))
        XCTAssertNil(decoded.signIn)
        XCTAssertEqual(decoded.statusText, "connected")
        var newer = json
        newer["signIn"] = "needs_review"
        XCTAssertEqual(try XCTUnwrap(ProviderRow(json: newer)).statusText, "needs review")
    }

    func testEveryStatusHasItsOwnWords() {
        let words = ProviderSignInStatus.allCases.map(\.humanText)
        XCTAssertEqual(Set(words).count, words.count)
        XCTAssertEqual(ProviderSignInStatus.allCases.map(\.rawValue),
                       ["signed_in", "checking", "not_checked", "signed_out", "expired"])
    }
}
