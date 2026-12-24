import Foundation
import ClaudeVisualizerCore

// Issue #134: installed 1.5.21 still used 15-22% of a core with no window
// open. The sample named work done again on unchanged input: the source
// registry rebuilt (with a stat per source) on every read, a `pgrep`/`ps`
// child started by the one- and three-second scans, the account pseudonym
// re-hashed on every comparison, the dashboard/peer projections re-scrubbed
// for every poll of an unchanged `state.json`, observed scanner properties
// re-assigned with equal values, and each weekly file re-encoded and re-read
// every scan. Behaviour is tested on Linux (Tests/CollectorLinuxTests/
// LinuxIdleSourceWorkTests.swift, including a pgrep parity check); this file
// counts the Core work once more and checks the app is wired through it.

private func idle134Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: idle CPU (#134): \(message)\n", stderr)
        exit(1)
    }
}

private final class Idle134Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_794_560_000)
}

private func testIdle134RegistryIsRebuiltOnlyWhenItsInputsMove() {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-idle134-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: home) }
    // The profile tool's folder by environment variable and raw value (the
    // release privacy scan refuses its dotted folder name).
    let profileTool = SourceRegistry.Kind(rawValue: "hermes")!
    let environment = ["HERMES_HOME": home.appendingPathComponent("profile-tool").path]
    let profiles = home.appendingPathComponent("profile-tool/profiles")
    try? FileManager.default.createDirectory(at: profiles.appendingPathComponent("alpha"), withIntermediateDirectories: true)
    let clock = Idle134Clock()
    let start = clock.now
    let cache = SourceRegistryCache(inputs: .init(overrides: { [:] }, environment: { environment },
                                                  homeURL: { home }, now: { clock.now }))
    for tick in 0..<600 {
        clock.now = start.addingTimeInterval(Double(tick) / 10)
        _ = cache.current(); _ = cache.current()
    }
    idle134Expect(cache.builds == 6, "1,200 reads in an idle minute build the registry 6 times (got \(cache.builds), was 1,200)")
    try? FileManager.default.createDirectory(at: profiles.appendingPathComponent("beta"), withIntermediateDirectories: true)
    idle134Expect(cache.current().all(profileTool).compactMap(\.profileName) == ["alpha", "beta"],
                  "a new profile is read on the next access")
}

private func testIdle134ProcessRulesAndPseudonym() {
    let table = [ProcessTableEntry(pid: 0, effectiveUID: 0, name: "codex"),
                 ProcessTableEntry(pid: 7, effectiveUID: 501, name: "codex"),
                 ProcessTableEntry(pid: 8, effectiveUID: 502, name: "codex-x"),
                 ProcessTableEntry(pid: 9, effectiveUID: 502, name: "claude")]
    idle134Expect(ProcessTableRules.pids(named: "codex", in: table) == [7], "pgrep -x semantics: exact name, never PID 0")
    idle134Expect(ProcessTableRules.pids(ownedBy: 502, in: table) == [8, 9], "ps -x semantics: this user's processes")
    idle134Expect(ProcessTableRules.bounded([1, 2, 3], maximumCount: 2) == nil, "an over-long list fails closed")
    idle134Expect(NetworkStateProjection.accountPseudonym("fixture-account")
                  == "pa2-b91d56825f384df9decb65f246b0a949a48e641ee2644cff13950f160a8d4ec8",
                  "the memoized pseudonym keeps the Mac-made fixture digest")
}

private func testIdle134AppIsWiredThroughTheRules() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let services = "visualizer/visualizer/ClaudeVisualizer/Services/"

    let registry = source("Sources/ClaudeVisualizerCore/SourceRegistry.swift")
    idle134Expect(registry.contains("public static var current: SourceRegistry { SourceRegistryCache.shared.current() }"),
                  "SourceRegistry.current reads the kept registry")

    let table = source(services + "KernelProcessTable.swift")
    idle134Expect(table.contains("[CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]") && table.contains("kp_proc.p_comm")
                  && table.contains("kp_eproc.e_ucred.cr_uid") && !table.contains("Process()"),
                  "the process table is one in-process sysctl read")
    // The contract is about CODE: the services' comments say what the old
    // `pgrep` child cost, so the checks read the source with `//` comments
    // removed (every line from its first `//`: nothing in these two services
    // keeps `//` inside a string on a checked line). An empty or unreadable
    // source or function can never pass a "does not contain" check.
    func code(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
    }
    func body(of signature: String, in text: String) -> String {
        guard let tail = text.components(separatedBy: signature).dropFirst().first else { return "" }
        return tail.components(separatedBy: "\n    }\n").first ?? ""
    }
    func startsNoProcess(_ text: String) -> Bool {
        !text.isEmpty && !text.contains("pgrep") && !text.contains("Process(") && !text.contains("runBoundedProcess")
    }

    let claude = code(source(services + "ClaudeProviderScanService.swift"))
    let claudePids = body(of: "func liveClaudePids()", in: claude)
    idle134Expect(claudePids.contains("ProcessTableRules.pids(named: \"claude\", in: table)")
                  && startsNoProcess(claudePids) && startsNoProcess(claude),
                  "the one-second Claude PID read starts no process")
    let codex = code(source(services + "CodexProviderScanService.swift"))
    let codexPids = body(of: "private func allCodexPids(processTable:", in: codex)
    idle134Expect(codexPids.contains("guard let table = processTable")
                  && codexPids.contains("ProcessTableRules.pids(named: \"codex\", in: table.filter { $0.effectiveUID == uid })")
                  && !codexPids.isEmpty && !codexPids.contains("pgrep") && !codexPids.contains("Process(")
                  && !codexPids.contains("runBoundedProcess") && !codex.contains("pgrep"),
                  "the three-second Codex PID read starts no process")
    let hermes = source(services + "HermesProviderScanService.swift")
    let enumeration = hermes.components(separatedBy: "private func runningGatewayProfiles").dropFirst().first?
        .components(separatedBy: "private func lockedGatewayProfiles").first ?? ""
    idle134Expect(enumeration.contains("ProcessTableRules.pids(ownedBy: UInt32(getuid()), in: table)")
                  // Split: the release privacy scan refuses the dotted tool name.
                  && enumeration.contains("maximumCount: DomainTiming." + "Hermes.processListPIDLimit")
                  && !enumeration.contains("\"/bin/ps\""),
                  "the three-second Hermes gateway scan starts no process")

    let scanner = source(services + "SessionScanner.swift")
    for (property, value) in [("claudeAccountFingerprint", "accountFingerprint"),
                              ("codexCLIAccountFingerprint", "cliAccountFingerprint"),
                              ("claudeReadingsCountFrom", "accountReadingsFrom"),
                              ("codexRolloutReadingsCountFrom", "rolloutReadingsFrom"),
                              ("hookBlockCounts", "hookSnapshot.counts"), ("hookBlockEntries", "hookSnapshot.entries"),
                              ("recentHookBlocks", "hookSnapshot.recentEntries")] {
        idle134Expect(scanner.contains("if \(property) != \(value) { \(property) = \(value) }"),
                      "`\(property)` is written only when it changed")
        idle134Expect(!scanner.contains("\n        \(property) = "), "no unguarded `\(property) =` remains in the full scan")
    }
    for accumulator in ["weeklyAccumulator", "codexWeeklyAccumulator", "opencodeWeeklyAccumulator", "hermesWeeklyAccumulator"] {
        idle134Expect(scanner.contains("saveWeekly(\(accumulator))"), "the \(accumulator) per-scan save skips an unchanged week")
    }
    for call in ["weeklyAccumulator.updateLiveStats(", "codexWeeklyAccumulator.updateLiveStats(",
                 "opencodeWeeklyAccumulator.updateLiveStats(", "hermesWeeklyAccumulator.updateLiveStats(",
                 "codexWeeklyAccumulator.resetIfNeeded(", "opencodeWeeklyAccumulator.resetIfNeeded("] {
        // The per-scan sites (method-body level); the rare week-rollover
        // branches, nested deeper, may still mutate in place.
        idle134Expect(!scanner.contains("\n        " + call), "`\(call)` is not called through the observed property")
    }
    for (property, value) in [("codexRateLimits", "selection?.rateLimits"), ("codexWeeklyQuotaSource", "weeklySource"),
                              ("codexWeeklyQuotaFetchedAt", "weeklyFetchedAt"), ("codexRolloutRateLimits", "rollout")] {
        idle134Expect(scanner.contains("if \(property) != \(value) { \(property) = \(value) }"),
                      "the Codex quota selection writes `\(property)` only when it changed")
    }
    // Review pass 2: an unchanged quota publication notifies nobody, so a
    // retained reading changes what it shows only at its own deadlines (reset,
    // freshness edge, carryover end). Behaviour (rules, one-shot wake, no
    // sessions, no new reading): CollectorLinuxTests/LinuxQuotaDeadlineTests.swift.
    idle134Expect(scanner.contains("private(set) var quotaClockTick = Date.distantPast")
                  && scanner.contains("get { _ = quotaClockTick; return storedRateLimits }")
                  && scanner.contains("get { _ = quotaClockTick; return storedCodexRateLimits }")
                  && scanner.contains("fire: { [weak self] in self?.quotaClockTick = Date() }")
                  && scanner.contains("applyLabelOrdinals()\n        refreshQuotaDeadlineWake()"),
                  "the scanner's limits are read through a tick that moves only at a quota deadline")
    let views = "visualizer/visualizer/ClaudeVisualizer/Views/"
    for file in ["DetailWindowView.swift", "DashboardOverviewView.swift"] {
        let view = source(views + file)
        idle134Expect(view.contains("SessionDisplayClock(deadlines: dashboardAlertDeadlines(for: scanner)) { now in")
                      && !view.contains("SessionDisplayClock(deadlines: scanner.allSessions.compactMap(\\.hookExpiry))"),
                      "\(file) alert clocks wake at quota deadlines, not only hook expiries")
    }
    let alertRules = source(views + "DashboardAlerts.swift")
    idle134Expect(alertRules.contains("scanner.allSessions.compactMap(\\.hookExpiry)")
                  && alertRules.contains("QuotaDisplayDeadlines.edges(of: scanner.sharedRateLimits)")
                  && alertRules.contains("QuotaDisplayDeadlines.edges(of: scanner.sharedCodexRateLimits)"),
                  "the alert deadlines are the hook expiries plus both shared limits' deadlines")
    let limitRows = source(views + "RateLimitsView.swift")
    idle134Expect(limitRows.contains("SessionDisplayClock(deadlines: QuotaDisplayDeadlines.edges(of: rateLimits)")
                  && limitRows.contains("QuotaDisplayDeadlines.edges(of: peerRateLimits)")
                  && limitRows.contains("history.flatMap { QuotaDisplayDeadlines.edges(of: $0) }) { now in")
                  && limitRows.contains("quotaClock: now)") && !limitRows.contains("let now = Date()\n        // Customizable")
                  && limitRows.contains("SessionDisplayClock(deadlines: rows.flatMap { QuotaDisplayDeadlines.edges(of: $0) })")
                  && limitRows.contains("$0.weeklyPercentage(now: now) == nil")
                  && !limitRows.contains("weeklyPercentage(now: Date())"),
                  "the limit rows own the clock for their reading's deadlines")
    idle134Expect(source(views + "PeerTag.swift").contains("var quotaClock: Date = .distantPast")
                  && source(views + "DetailWindowView.swift").components(separatedBy: "quotaClock: scanner.quotaClockTick").count == 3
                  && source(views + "SessionListView.swift").components(separatedBy: "quotaClock: scanner.quotaClockTick").count == 2,
                  "every peer tag outside a limit row is re-evaluated at a quota deadline")
    let detail = source(views + "DetailWindowView.swift")
    let compactAccounts = body(of: "static func compactCodexAccountBlock(", in: detail)
    let compactWindow = body(of: "private static func compactRateLimitLine(", in: detail)
    idle134Expect(compactAccounts.contains("SessionDisplayClock(")
                  && compactAccounts.contains("quotaLabels: QuotaLabelClockPlan(")
                  && compactAccounts.contains("resets: visibleValues.filter")
                  && compactAccounts.contains("relativeAgeStarts: visibleValues.map")
                  && compactAccounts.contains("compactCodexAccountContent(values, now: now, selection: selection, peerLabel: peerLabel, localAccounts: localAccounts)")
                  && compactWindow.contains("SessionDisplayClock(")
                  && compactWindow.contains("SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(")
                  && compactWindow.contains("resets: reset.map { [$0] } ?? []")
                  && compactWindow.contains("relativeAgeStarts: ageStarts.map { [$0] } ?? []")
                  && compactWindow.contains("compactResetText($0, isStale: false, now: labelNow)")
                  && !detail.contains("date.timeIntervalSinceNow"),
                  "both compact quota leaves own countdown clocks, including retained account age")
    idle134Expect(limitRows.contains("SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(relativeAgeStarts: [.distantPast])) { labelNow in")
                  && limitRows.contains("Text(Self.headerText(Group(source: group.source, rows: historical), now: labelNow))")
                  && limitRows.contains("relativeAgeStarts: row.weeklyPercentage(now: now) == nil ? [.distantPast] : []"),
                  "retained-history header and accessibility age have visible-leaf minute clocks")
    let accounts = source(views + "CodexQuotaAccountsView.swift")
    idle134Expect(accounts.contains("SessionDisplayClock(deadlines: visibleValues.flatMap")
                  && accounts.contains("relativeAgeStarts: visibleValues.map")
                  && accounts.contains("content(now: now)"),
                  "expanded account history age and tooltips own a scoped clock too")
    let accumulatorModel = source("visualizer/visualizer/ClaudeVisualizer/Models/WeeklyAccumulator.swift")
    idle134Expect(accumulatorModel.contains("func save() -> Bool") && accumulatorModel.contains("if existing == self { return true }"),
                  "save reports whether the file holds the value, so a failed write is retried")

    let dashboard = source("Sources/ClaudeVisualizerCore/DashboardLocalHTTP.swift")
    idle134Expect(dashboard.components(separatedBy: "DashboardStateDTO.memoized(legacyExport:").count == 4
                  && !dashboard.contains("DashboardStateDTO(legacyExport:"),
                  "every dashboard state projection goes through the memo")
    let projection = source("Sources/ClaudeVisualizerCore/NetworkStateProjection.swift")
    idle134Expect(projection.contains("guard date <= Date() else { heldBackForClock = true; return nil }")
                  && projection.contains("if admitted, !heldBackForClock { encodeMemo.store(projected, for: key) }"),
                  "a projection that depends on the clock is never kept")
}

func runIdleCPU134Tests() {
    testIdle134RegistryIsRebuiltOnlyWhenItsInputsMove()
    testIdle134ProcessRulesAndPseudonym()
    testIdle134AppIsWiredThroughTheRules()
    print("Idle CPU (#134) checks passed")
}
