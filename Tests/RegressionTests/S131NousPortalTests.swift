import Foundation
import ClaudeVisualizerCore

// Session 131 (F-126) — Nous Portal balance + per-profile spend. Nous shows the
// balance only to the Portal sign-in (API keys get no balance route and no
// x-nous-credits-* headers — verified live), so the owner chose a sign-in that
// belongs to Visualizer alone and is read and renewed by Hermes' own code.
// Spend comes from the usage ledger's `nous-portal` route.

private func s131Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s131Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

private func s131Micro(_ value: Int64) -> MicroUSD {
    guard let money = try? MicroUSD(value) else { fputs("FAIL: bad micro-USD\n", stderr); exit(1) }
    return money
}

private func s131Fact(
    _ event: String, day: String, profile: String, installation: String = "inst-local",
    provider: String = "nous-portal", money: [UsageLedgerMoneyAmount]
) -> UsageLedgerFact {
    let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 12 * 3_600_000
    return UsageLedgerFact(
        installationID: installation, measurementSource: "s131-hermes-probe", sourceEventID: event, sourceRevision: 1,
        harness: .hermes, profileID: profile, provider: provider, model: "nous/hermes-5", billingClass: .meteredAPI,
        quality: .estimated, periodGrain: .day, dayKey: day,
        counts: UsageLedgerCounts(totalTokens: 1_000, inputTokens: 800, outputTokens: 200, apiCallCount: 1),
        money: money, sourceAtMs: ms, observedAtMs: ms
    )
}

func runS131NousPortalTests() {
    // 1. The probe envelope: Hermes' total wins, the parts are the fallback,
    //    the last line is the envelope, and every failure is a bounded state.
    let now = Date(timeIntervalSince1970: 1_790_335_000)
    let ok = #"{"state":"ok","totalUsable":"18.4012","subscriptionRemaining":"12.0000","purchasedRemaining":"6.4012","monthlyCredits":"22.0000","rolloverCredits":"0.0000","periodEnd":"2026-10-12","plan":"plus","paidAccess":true,"version":"visualizer-nous-probe/1"}"#
    if case .balance(let reading) = NousPortalProbeParser.parse(Data(("Hermes banner\n" + ok + "\n").utf8), observedAt: now) {
        s131Expect(reading.balance == Decimal(string: "18.40"), "the total usable credits are the balance, rounded to cents")
        s131Expect(reading.subscriptionRemaining == 12 && reading.purchasedRemaining == Decimal(string: "6.40"),
                   "the subscription and purchased parts are kept for the tooltip")
        s131Expect(reading.plan == "plus" && reading.periodEnd == "2026-10-12" && reading.observedAt == now,
                   "plan, period end and the read time carry through")
    } else {
        s131Expect(false, "an ok envelope after Hermes' own output parses as a balance")
    }
    let partsOnly = #"{"state":"ok","subscriptionRemaining":"3.5","purchasedRemaining":"1.25"}"#
    if case .balance(let reading) = NousPortalProbeParser.parse(Data(partsOnly.utf8), observedAt: now) {
        s131Expect(reading.balance == Decimal(string: "4.75"), "without a total, the balance is subscription + purchased")
    } else {
        s131Expect(false, "an envelope with only the parts still parses")
    }
    s131Expect(NousPortalProbeParser.parse(Data(#"{"state":"ok"}"#.utf8), observedAt: now) == .unavailable,
               "an ok envelope with no amount is not a $0 balance")
    s131Expect(NousPortalProbeParser.parse(Data(#"{"state":"signedOut"}"#.utf8), observedAt: now) == .signedOut,
               "signed out is its own state")
    s131Expect(NousPortalProbeParser.parse(Data(#"{"state":"signInExpired"}"#.utf8), observedAt: now) == .signInExpired,
               "an expired sign-in is its own state")
    s131Expect(NousPortalProbeParser.parse(Data(#"{"state":"refused"}"#.utf8), observedAt: now) == .unavailable,
               "a refused probe is unavailable, never a balance")
    s131Expect(NousPortalProbeParser.parse(Data("not json".utf8), observedAt: now) == .unavailable,
               "garbage output is unavailable")
    s131Expect(NousPortalProbeParser.parse(Data(#"{"state":"ok","totalUsable":"1e9"}"#.utf8), observedAt: now) == .unavailable,
               "exponent or out-of-bound amounts are refused")

    // 2. The probe's boundaries, read from its text: it runs only in the
    //    Visualizer sign-in home, reads through Hermes' own function (so Hermes
    //    renews and locks the sign-in), and never touches the token itself.
    let script = NousPortalBalanceProbe.script
    s131Expect(script.contains(#"os.path.join(HOME, "Library", "Application Support", "visualizer", "nous-login")"#)
               && script.contains(#"emit({"state": "refused"})"#),
               "the probe refuses any Hermes home but the Visualizer sign-in home")
    s131Expect(NousPortalLogin.homeRelativePath == "Library/Application Support/visualizer/nous-login",
               "the Swift and Python sides name the same sign-in home")
    s131Expect(script.contains("get_nous_portal_account_info(force_fresh=True)"),
               "the balance is read through Hermes' own account function")
    for forbidden in ["access_token", "refresh_token", "Authorization", "urllib", "email", "org_id", "auth.json\", \"w"] {
        s131Expect(!script.contains(forbidden), "the probe never handles \(forbidden) itself")
    }
    s131Expect(NousPortalBalanceProbe.arguments.first == "-I", "the probe runs Python in isolated mode")
    s131Expect(NousPortalLogin.signInCommand.hasPrefix("HERMES_HOME=\"$HOME/Library/Application Support/visualizer/nous-login\" hermes auth add nous"),
               "the sign-in command targets the Visualizer home, never an agent profile")
    s131Expect(!NousPortalLogin.signInCommand.contains("hermes portal"),
               "never `hermes portal`, which also switches the profile's model to Nous")

    // 2b. Hermetic run: pointed at an agent's home, the probe refuses before
    //     importing anything (system Python, no Hermes needed).
    if FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = NousPortalBalanceProbe.arguments
        process.environment = ["HOME": NSHomeDirectory(), "HERMES_HOME": NSHomeDirectory() + "/.hermes/profiles/p01",
                               "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil {
            process.waitUntilExit()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            s131Expect(String(decoding: output, as: UTF8.self).contains(#""state":"refused""#),
                       "the probe refuses an agent profile's Hermes home")
        }
    }

    // 3. Spend: this Mac's `nous-portal` facts by profile over today / week /
    //    month, from a real ledger. Thursday 2026-09-24 — the week began Monday
    //    09-21, the month 09-01.
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-s131-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("usage-ledger.db").path
    do {
        let writer = try UsageLedgerStore(path: path)
        _ = try writer.adoptLocalInstallation(proposedInstallationID: "inst-local", machineID: "mac-s131local", createdAtMs: 1_770_000_000_000)
        try writer.registerInstallation(installationID: "inst-other", machineID: "mac-s131other", createdAtMs: 1_770_000_000_000)
        let estimated = { (micros: Int64) in [UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: s131Micro(micros))] }
        _ = try writer.apply(facts: [
            s131Fact("p-today", day: "2026-09-24", profile: "p01", money: estimated(120_000)),
            s131Fact("p-mon", day: "2026-09-21", profile: "p01", money: estimated(1_280_000)),
            s131Fact("p-early", day: "2026-09-03", profile: "p01", money: estimated(2_360_000)),
            s131Fact("p-august", day: "2026-08-30", profile: "p01", money: estimated(9_000_000)),
            // Actual and estimated on one fact: counted once, at the actual.
            s131Fact("c-both", day: "2026-09-22", profile: "c001",
                     money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: s131Micro(500_000)),
                             UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: s131Micro(700_000))]),
            // Another Mac's import and another route never count here.
            s131Fact("o-peer", day: "2026-09-24", profile: "s01", installation: "inst-other", money: estimated(4_000_000)),
            s131Fact("d-route", day: "2026-09-24", profile: "s01", provider: "deepseek", money: estimated(3_000_000)),
        ], cursor: nil)
        writer.close()

        let thursday = AccountingCalendar.date(fromDayKey: "2026-09-24")!.addingTimeInterval(15 * 3600)
        let window = NousPortalSpendRules.window(now: thursday)
        s131Expect(window?.today == "2026-09-24" && window?.weekStart == "2026-09-21" && window?.monthStart == "2026-09-01",
                   "today, Monday and the 1st in the accounting zone")
        let spends = try NousPortalSpendRules.readSpends(ledgerPath: path, measurementSources: ["s131-hermes-probe"], now: thursday)
        s131Expect(spends.map(\.profile) == ["c001", "p01"], "one line per profile with Nous spend, this Mac only: \(spends.map(\.profile))")
        let p01 = spends.first { $0.profile == "p01" }
        s131Expect(p01?.todayMicroUSD == 120_000 && p01?.weekMicroUSD == 1_400_000 && p01?.monthMicroUSD == 3_760_000,
                   "p01: today $0.12, week $1.40, month $3.76 (August excluded)")
        s131Expect(p01?.isEstimated == true, "Hermes' estimate is flagged as an estimate")
        let c001 = spends.first { $0.profile == "c001" }
        s131Expect(c001?.weekMicroUSD == 500_000 && c001?.isEstimated == false,
                   "a fact with both amounts counts once, at the provider-reported one")

        // A week that starts in the previous month still reads its Monday.
        let firstOct = AccountingCalendar.date(fromDayKey: "2026-10-01")!.addingTimeInterval(12 * 3600)
        let octWindow = NousPortalSpendRules.window(now: firstOct)
        s131Expect(octWindow?.from == "2026-09-28" && octWindow?.monthStart == "2026-10-01",
                   "on Oct 1 the read starts at Monday Sep 28, and the month at Oct 1")
    } catch {
        s131Expect(false, "the Nous spend ledger read works: \(error)")
    }

    // 4. Wiring: the row sits beside OpenRouter in BOTH dashboard layouts, and
    //    Settings offers the sign-in command.
    let dashboard = s131Source("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift")
    s131Expect(dashboard.contains("if nous.hasSomethingToShow { nousPortalAccountRow }")
               && dashboard.components(separatedBy: "apiBalancesGroup\n").count - 1 >= 2,
               "the Nous row sits in the API balances group, which renders in both layouts")

    // 5. Owner polish (s131): the collapsed plan headers carry percentages
    //    only; the balances ride the "API balances" header, which starts
    //    closed and owns the refresh loop (so a closed group still updates);
    //    compact mode draws GLM/Kimi as one-line bars from the same window rule.
    s131Expect(dashboard.contains("let summary = connectorParts.joined(separator:"),
               "the collapsed Other plans line lists plan percentages only")
    s131Expect(!dashboard.contains("parts.append(deepSeekSummaryPart)") && !dashboard.contains("parts.append(nousSummaryPart)"),
               "the collapsed Limits & balances line carries no dollar amounts")
    s131Expect(dashboard.contains("@State private var showAPIBalances = false"), "API balances start closed")
    s131Expect(dashboard.contains("[deepSeekSummaryPart, openRouterSummaryPart, nousSummaryPart]"),
               "the API balances header carries every balance")
    // 1.5.0: balances refresh on an app-owned clock, not from a view, so they
    // update with the dashboard closed or never opened.
    s131Expect(dashboard.contains("private var apiBalancesGroup: some View {"), "the API balances group exists")
    s131Expect(!dashboard.contains("refreshIfStale()"),
               "no view owns a balance refresh loop")
    let coordinator = s131Source("visualizer/visualizer/ClaudeVisualizer/Services/QuotaCoordinator.swift")
    if let owner = coordinator.range(of: "final class BalanceRefreshCoordinator {") {
        let body = String(coordinator[owner.upperBound...].prefix(900))
        s131Expect(body.contains("DeepSeekBalanceCoordinator.shared.refreshIfStale()")
                    && body.contains("OpenRouterAccountCoordinator.shared.refreshIfStale()")
                    && body.contains("NousPortalAccountCoordinator.shared.refreshIfStale()"),
                   "one app-owned refresh loop covers the three accounts")
    } else {
        s131Expect(false, "the app-owned balance refresh coordinator exists")
    }
    s131Expect(dashboard.contains("compactConnectorBlock(observation, now: now)")
               && dashboard.contains("RateLimitsView.visibleConnectorWindows(observation, now: now)"),
               "compact mode draws GLM/Kimi as compact lines from the shared window rule")
    // #65: Nous lives in Settings › Providers.
    let settings = s131Source("visualizer/visualizer/ClaudeVisualizer/Views/ProviderSettingsView.swift")
    s131Expect(settings.contains("NousPortalLogin.signInCommand") && settings.contains("private func nousGroup("),
               "Settings › Providers shows the Nous sign-in command")
}
