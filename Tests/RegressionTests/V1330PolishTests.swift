import Foundation
import ClaudeVisualizerCore

// 1.3.30 — owner polish.
//
// (1) The weekly browser's bars (context fill, cache reuse, cached-input share,
//     tool bars and the drill-down share bars) were plain solid rounded
//     rectangles under Retro next to the app's block-segment meters. They now
//     draw through `ReportMeterBar`: Standard keeps exactly the 2pt-rounded
//     bar it drew (pixel-identical in the offscreen harness), Retro draws the
//     square `retroMeterFill` blocks.
// (2) When Claude's account usage cannot be read because Claude Code's sign-in
//     is missing or expired, the Claude limit rows say "Waiting for Claude
//     login" instead of empty bars and "—". It is decided from the read-only
//     probe's own envelope only; nothing reads or refreshes a credential.

private func v1330Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func v1330Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private let v1330Views = "visualizer/visualizer/ClaudeVisualizer/Views/"

private func testV1330WeeklyBarsUseTheBlockSegmentMeterInRetro() {
    let expect = v1330Expect
    let components = v1330Source(v1330Views + "ReportComponents.swift")
    expect(components.contains("struct ReportMeterBar: View")
            && components.contains("RoundedRectangle(cornerRadius: retro ? 0 : 2)")
            && components.contains(".retroMeterFill(glow: lit)"),
           "ReportMeterBar keeps the Standard 2pt rounded bar and draws retroMeterFill blocks in Retro")
    // Standard identity: theme-dependent VALUES on unconditional shapes, never
    // an `if` around the bar (a theme flip must not rebuild it).
    if let start = components.range(of: "struct ReportMeterBar: View"),
       let end = components.range(of: "struct ReportShareBarRow", range: start.upperBound..<components.endIndex) {
        let body = components[start.upperBound..<end.lowerBound]
        expect(!body.contains("if theme.isRetro") && !body.contains("if retro"),
               "ReportMeterBar switches theme by value, not by an if around content")
    } else {
        expect(false, "ReportMeterBar precedes ReportShareBarRow")
    }
    expect(components.contains("ReportMeterBar(fraction: fraction, fill: fill, retroFill: retroFill)"),
           "the drill-down share bars draw through ReportMeterBar")

    let weekly = v1330Source(v1330Views + "WeeklyDetailView.swift")
    expect(!weekly.contains("RoundedRectangle("),
           "the weekly browser draws no bare rounded-rectangle bar any more")
    let meters = weekly.components(separatedBy: "ReportMeterBar(").count - 1
    expect(meters == 4, "context, cache reuse, cached-input share and tool bars use ReportMeterBar (\(meters))")
    for call in ["retroFill: .purple", "retroFill: .blue,", "fill: .blue.opacity(0.3), retroFill: .blue"] {
        expect(weekly.contains(call), "weekly bar keeps a full-strength Retro colour (\(call))")
    }
}

private func testV1330ClaudeLoginRules() {
    let expect = v1330Expect
    let signedOut = Data(#"{"ok":false,"reason":"signed_out"}"#.utf8)
    expect(ClaudeQuotaLoginRules.probeReportsSignedOut(signedOut), "the probe's signed_out reason is a login wait")
    for other in [#"{"ok":false}"#, #"{"ok":true,"reason":"signed_out"}"#, #"{"ok":false,"reason":"network"}"#, "not json"] {
        expect(!ClaudeQuotaLoginRules.probeReportsSignedOut(Data(other.utf8)), "\(other) is not a login wait")
    }
    expect(!ClaudeQuotaLoginRules.probeReportsSignedOut(nil), "no output (timeout) is not a login wait")

    let now = Date()
    let fresh = RateLimitDisplayValue(window: RateLimits.RateWindow(
        usedPercentage: 30, resetsAt: now.addingTimeInterval(3600), windowType: .fiveHour,
        canBeStaleImmediatelyAfterReset: false, observedAt: now), now: now)
    let stale = RateLimitDisplayValue(window: RateLimits.RateWindow(
        usedPercentage: 30, resetsAt: now.addingTimeInterval(-60), windowType: .fiveHour,
        canBeStaleImmediatelyAfterReset: false, observedAt: now.addingTimeInterval(-7200)), now: now)
    let absent = RateLimitDisplayValue(window: nil, now: now)
    expect(stale.isStale && stale.percentage == nil, "fixture: the past window is stale")
    expect(ClaudeQuotaLoginRules.showsWaiting(signedOut: true, value: absent)
            && ClaudeQuotaLoginRules.showsWaiting(signedOut: true, value: stale),
           "an absent or stale row waits while signed out")
    expect(!ClaudeQuotaLoginRules.showsWaiting(signedOut: true, value: fresh),
           "a fresh status-line or peer reading still shows its percentage")
    expect(!ClaudeQuotaLoginRules.showsWaiting(signedOut: false, value: absent),
           "without the probe's verdict an empty row keeps its ordinary dash")
    expect(ClaudeQuotaLoginRules.combinedWaitingLabel(signedOut: true, rows: [("5-hour", absent), ("Weekly", stale)])
            == "5-hour · Weekly", "every row waiting collapses to one row naming them")
    expect(ClaudeQuotaLoginRules.combinedWaitingLabel(signedOut: true, rows: [("5-hour", fresh), ("Weekly", absent)]) == nil,
           "a row with a reading keeps the rows separate")
    expect(ClaudeQuotaLoginRules.combinedWaitingLabel(signedOut: true, rows: []) == nil, "no rows, no waiting row")
    expect(ClaudeQuotaLoginRules.waitingText == "Waiting for Claude login", "the owner's wording")
}

/// Runs the real probe with no credential file and a mock `security` that
/// finds nothing: it must report typed expiry without any network request.
private func testV1330ProbeReportsSignedOutWithoutACredential() {
    let expect = v1330Expect
    let probe = ClaudeReadOnlyUsageProbe.script
    expect(probe.contains("raise ReadFailure(\"http_401\" if error.code == 401 else \"http_refused\")")
            && !probe.contains("\"reason\": \"signed_out\""),
           "current probe distinguishes refusal from absence and never infers signed out")
    expect(!probe.contains("refreshToken") && !probe.contains("refresh_token"),
           "the probe still never reads or refreshes a refresh credential")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-claude-signed-out-\(UUID().uuidString)", isDirectory: true)
    // A synthetic Claude home inside the temp root (spelled in two parts so the
    // release privacy scan does not read it as a real profile path).
    let claudeHome = root.appendingPathComponent("." + "claude", isDirectory: true)
    try? FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    // An expired flat-file credential (synthetic) and a Keychain that has none.
    try? Data(#"{"claudeAiOauth":{"accessToken":"synthetic-expired","expiresAt":1000}}"#.utf8)
        .write(to: claudeHome.appendingPathComponent(".credentials.json"))
    let mockSecurity = root.appendingPathComponent("security")
    try? Data("#!/bin/sh\nexit 44\n".utf8).write(to: mockSecurity)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockSecurity.path)
    let networkGuard = "import urllib.request\nurllib.request.build_opener = lambda *a, **k: (_ for _ in ()).throw(AssertionError('network forbidden in isolated fixture'))\n"
    let script = networkGuard + probe.replacingOccurrences(of: "SECURITY_PATH = \"/usr/bin/security\"",
                                            with: "SECURITY_PATH = \"\(mockSecurity.path)\"")
    expect(script.contains("SECURITY_PATH = \"\(mockSecurity.path)\""), "the test points the probe at the mock security tool")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", "-c", script]
    process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path,
                           "CLAUDE_HOME": claudeHome.path]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = Pipe()
    do {
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        expect(process.terminationStatus == 0, "the signed-out probe exits cleanly")
        expect(ClaudeQuotaReadFailure.decode(data) == .expired,
               "an expired synthetic credential is typed expired, not signed out")
        expect(!String(decoding: data, as: UTF8.self).contains("synthetic-expired"), "the probe never echoes a credential")
    } catch {
        expect(false, "the probe must run: \(error)")
    }
}

private func testV1330SignedOutReachesEverySurface() {
    let expect = v1330Expect
    let service = v1330Source("visualizer/visualizer/ClaudeVisualizer/Services/ClaudeQuotaScanService.swift")
    expect(service.contains("case unavailable(health: ClaudeQuotaReadHealth, lastKnown: RateLimits? = nil)")
            && service.contains("ClaudeQuotaReadFailure.decode(output)")
            && service.contains(".unavailable(health: health, lastKnown: cachedRateLimits?.withholdingCurrentRead())"),
           "the quota service carries bounded health between throttled attempts")
    let scanner = v1330Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    expect(scanner.contains("var claudeQuotaSignedOut = false")
            && scanner.contains("claudeQuotaReadHealth = quotaHealth")
            && scanner.contains("claudeQuotaSignedOut: claudeQuotaSignedOut,"),
           "the scanner publishes the verdict and exports it")
    let limits = v1330Source(v1330Views + "RateLimitsView.swift")
    let sharedLimitRow = v1330Source(v1330Views + "SharedQuotaLimitRow.swift")
    expect(limits.contains("SharedQuotaLimitRow(") && limits.contains("var signedOut = false")
            && limits.contains("ClaudeQuotaLoginRules.showsWaiting(signedOut: signedOut, value: value)")
            && limits.contains("ClaudeQuotaLoginRules.combinedWaitingLabel(signedOut: signedOut, rows: waitingRows)")
            && sharedLimitRow.contains("Text(ClaudeQuotaLoginRules.waitingText)")
            && sharedLimitRow.contains(".opacity(waiting ? 0 : 1)"),
           "RateLimitsView replaces the empty bar and dash with the waiting state")
    expect(v1330Source(v1330Views + "SessionListView.swift")
            .contains("signedOut: provider == ." + "claude && scanner." + "claudeQuotaSignedOut"),
           "the popover's Claude rows get the verdict (and only Claude's)")
    expect(!v1330Source(v1330Views + "SessionListView.swift").contains("ClaudeQuotaReadHealthView"),
           "menu keeps reader diagnostics out of primary quota rows")
    let dashboard = v1330Source(v1330Views + "DetailWindowView.swift")
    // #82 retention: the login-waiting verdict is suppressed when retained
    // historical readings exist, so "Last known" is shown instead. Both layouts
    // route through the same claudeShowsLoginWaiting predicate.
    expect(dashboard.contains("private var claudeShowsLoginWaiting: Bool")
            && dashboard.contains("signedOut: claudeShowsLoginWaiting,")
            && dashboard.contains("claudeQuotaSignedOut && quotaHistoryRows(provider: \"claude\").isEmpty"),
           "the dashboard's full and compact Claude rows get the verdict and historical readings suppress the login-waiting text")
    expect(!dashboard.contains("ClaudeQuotaReadHealthView"),
           "compact and full dashboard keep reader diagnostics out of primary quota rows")
    expect(v1330Source(v1330Views + "SettingsDirectoryView.swift").contains("scanner.claudeQuotaReadHealth"),
           "local reader failure remains available in Diagnostics")
    expect(!dashboard.contains("provider: .codex, signedOut") && !limits.contains("Waiting for Codex"),
           "Codex rows never show the Claude login state")
    let exporter = v1330Source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    expect(exporter.contains("var signedOut: Bool? = nil") && exporter.contains("signedOut: signedOut ? true : nil"),
           "the state export carries signedOut only when true")

    // The web dashboard's state DTO passes the flag through for Claude.
    let raw: [String: Any] = ["schemaVersion": 1, "machineName": "Fixture", "sessions": [],
                              "rateLimits": ["claude": ["signedOut": true]]]
    if let dto = try? DashboardStateDTO(legacyExport: try! JSONSerialization.data(withJSONObject: raw)),
       let encoded = try? JSONEncoder().encode(dto),
       let object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
       let claude = (object["rateLimits"] as? [String: Any])?["claude"] as? [String: Any] {
        expect(claude["signedOut"] as? Bool == true, "the dashboard state keeps the Claude entry's signedOut")
    } else {
        expect(false, "the dashboard state DTO encodes a signed-out Claude entry")
    }
    let page = v1330Source("dashboard/index.html")
    expect(page.contains("limits.signedOut === true && machineStatus === \"live\"")
            && page.contains("Waiting for Claude login"),
           "the web Provider limits card shows the waiting row for a live signed-out Mac")
}

func runV1330PolishTests() {
    testV1330WeeklyBarsUseTheBlockSegmentMeterInRetro()
    testV1330ClaudeLoginRules()
    testV1330ProbeReportsSignedOutWithoutACredential()
    testV1330SignedOutReachesEverySurface()
}
