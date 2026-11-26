import Foundation
import ClaudeVisualizerCore

// Issue #157: an installed 1.5.23 listed `claude-directsdk-cwd-501`
// in Recent Events · This Mac, with a green check. That folder is the private
// working folder Hermes' Claude-subscription backend gives the `claude -p`
// run it starts for a Hermes turn (#148). The Mac scanner only knew the SDK
// rule (`sdk-cli` in a temp folder), so the helper run (`hermes-agent`) was
// a Claude Code root: a row, a Claude Code count, a Recent Events entry when
// it went idle and a completion / "session ended" notification. One Core rule,
// `ScannerDecisionRules.isClaudeOneShotRun`, now decides for the Mac scanner
// and the Linux collector (Tests/CollectorLinuxTests/
// LinuxHermesHelperRun*Tests.swift). This file replays the scanner's root
// decision through the Core event, notification and count rules, and checks
// the app wiring.

private func helperEventsExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: helper runs (#157): \(message)\n", stderr)
        exit(1)
    }
}

/// One live run as the scanner sees it in a scan.
private struct HelperEventsRun {
    let id: String
    let provider: SessionProvider
    let cwd: String
    let entrypoint: String?
    let isWorking: Bool

    var displayName: String { (cwd as NSString).lastPathComponent }

    var eventSnapshot: RecentSessionEventStore.SessionSnapshot {
        RecentSessionEventStore.SessionSnapshot(id: id, provider: provider.rawValue, displayName: displayName,
                                                logicalKey: cwd, isActive: isWorking)
    }

    var notificationSnapshot: NotificationDecisionRules.SessionSnapshot {
        NotificationDecisionRules.SessionSnapshot(id: id, displayName: displayName,
                                                  currentTaskIsActive: isWorking,
                                                  currentTaskStart: isWorking ? helperEventsStart : nil,
                                                  lastEntryDate: helperEventsStart.addingTimeInterval(30),
                                                  turnCount: 1)
    }
}

private let helperEventsStart = Date(timeIntervalSince1970: 1_794_600_000)
// Raw values: the release privacy scan reads a dot before a tool name as a path.
private let helperEventsClaudeCode = SessionProvider(rawValue: "claude")!
private let helperEventsHermes = SessionProvider(rawValue: "hermes")!
private let helperEventsHelperFolder = "/" + "var/folders/xy/abc123/T/claude-directsdk-cwd-501"
private let helperEventsHelperId = "a1b2c3d4-0000-4000-8000-000000000157"

private struct HelperEventsReplay {
    var events: [RecentSessionEvent] = []
    var notifications: [NotificationDecisionRules.Candidate] = []
    var rootTotals: [Int] = []
    var rootReady: [Int] = []
}

/// Three scans: everything works; everything is idle; the helper run's
/// process exited. `isRoot` is the scanner's per-run decision.
private func helperEventsReplay(isRoot: (String, String?) -> Bool) -> HelperEventsReplay {
    let builder = "/srv/accounts/a/work/builder"
    let reviewer = "/srv/accounts/a/work/reviewer"
    func scan(_ working: Bool, helperAlive: Bool) -> [HelperEventsRun] {
        var runs = [
            HelperEventsRun(id: "builder-session", provider: helperEventsClaudeCode, cwd: builder, entrypoint: "cli", isWorking: working),
            HelperEventsRun(id: "reviewer-session", provider: helperEventsHermes, cwd: reviewer, entrypoint: nil, isWorking: working),
        ]
        if helperAlive {
            runs.append(HelperEventsRun(id: helperEventsHelperId, provider: helperEventsClaudeCode, cwd: helperEventsHelperFolder,
                                        entrypoint: "hermes-agent", isWorking: working))
        }
        return runs
    }
    let scans = [scan(true, helperAlive: true), scan(false, helperAlive: true), scan(false, helperAlive: false)]

    var replay = HelperEventsReplay()
    var store = RecentSessionEventStore()
    var previous: [SessionProvider: [String: HelperEventsRun]] = [:]
    for (index, runs) in scans.enumerated() {
        let now = helperEventsStart.addingTimeInterval(Double(60 * (index + 1)))
        let claude = runs.filter { $0.provider == helperEventsClaudeCode && isRoot($0.cwd, $0.entrypoint) }
        let hermes = runs.filter { $0.provider == helperEventsHermes }
        for (provider, current) in [(helperEventsClaudeCode, claude), (helperEventsHermes, hermes)] {
            let before = previous[provider] ?? [:]
            store.reconcile(
                previous: before.mapValues(\.eventSnapshot),
                current: current.map(\.eventSnapshot),
                provider: provider.rawValue,
                activeBlockers: RecentSessionEventStore.canonicalBlockers(
                    replacingProvider: provider.rawValue, current: current.map(\.eventSnapshot),
                    claude: claude.map(\.eventSnapshot), codex: [], hermes: hermes.map(\.eventSnapshot)),
                now: now)
            replay.notifications += NotificationDecisionRules.candidates(
                sessions: current.map(\.notificationSnapshot),
                previousSessions: before.mapValues(\.notificationSnapshot),
                rateLimits: nil, latestHookBlock: nil, previousHookBlockKey: nil,
                provider: provider, settings: NotificationDecisionRules.Settings(), now: now,
                resetTimeText: { _ in "" }, hasBaseline: index > 0)
            previous[provider] = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        }
        let counts = ExternalStateRules.counts(for: claude.map { $0.isWorking ? "working" : "available" })
        replay.rootTotals.append(counts.total)
        replay.rootReady.append(counts.available)
    }
    replay.events = store.events
    return replay
}

private func testHelperRunsAreNotListedCountedOrAnnounced() {
    let replay = helperEventsReplay(isRoot: { !ScannerDecisionRules.isClaudeOneShotRun(cwd: $0, entrypoint: $1) })
    let mentions: (String) -> Bool = { $0.contains("claude-directsdk-cwd") || $0.contains(helperEventsHelperId) }

    helperEventsExpect(!replay.events.contains { mentions($0.sessionName) || mentions($0.sessionId) || mentions($0.logicalKey) },
                       "no Recent Events entry for the helper run (got \(replay.events.map(\.sessionName)))")
    helperEventsExpect(!replay.notifications.contains { mentions($0.id) || mentions($0.title) },
                       "no completion or session-ended notification for the helper run (got \(replay.notifications.map(\.id)))")
    helperEventsExpect(replay.rootTotals == [1, 1, 1] && replay.rootReady == [0, 1, 1],
                       "Claude Code counts only the real session (totals \(replay.rootTotals), ready \(replay.rootReady))")

    // The real sessions next to it are unchanged.
    helperEventsExpect(replay.events.contains { $0.provider == "claude" && $0.sessionName == "builder" && $0.message == "available" },
                       "the real Claude Code session still has its Recent Events entry")
    helperEventsExpect(replay.events.contains { $0.provider == "hermes" && $0.sessionName == "reviewer" && $0.message == "available" },
                       "the Hermes session's Recent Events entry is unchanged")
    helperEventsExpect(replay.notifications.contains { $0.reason.rawValue == "claudeTaskCompletion" && $0.id.contains("builder-session") },
                       "the real Claude Code session still announces its finish")
    helperEventsExpect(replay.notifications.contains { $0.reason.rawValue == "hermesTaskCompletion" && $0.id.contains("reviewer-session") },
                       "the Hermes session still announces its finish")

    // The rule the Mac scanner used before #157 (SDK one-shots only) let the
    // same helper run through: an entry, a completion and a "session ended".
    let before = helperEventsReplay(isRoot: { !ScannerDecisionRules.isClaudeSdkTemporarySession(cwd: $0, entrypoint: $1) })
    helperEventsExpect(before.events.contains { $0.sessionName == "claude-directsdk-cwd-501" },
                       "control: the SDK-only rule listed the helper run in Recent Events (issue #157)")
    helperEventsExpect(before.notifications.contains { $0.reason.rawValue == "sessionDeath" && $0.id.contains(helperEventsHelperId) },
                       "control: the SDK-only rule announced the helper run's end")
    helperEventsExpect(before.rootTotals == [2, 2, 1], "control: the SDK-only rule counted it (\(before.rootTotals))")
}

private func testTheOneRule() {
    let rule = ScannerDecisionRules.isClaudeOneShotRun
    let scratch = "/srv/accounts/a/profiles/p/cache/scratch/claude-directsdk-cwd-1000"
    helperEventsExpect(rule(helperEventsHelperFolder, "hermes-agent"), "a Mac's helper run is a one-shot")
    helperEventsExpect(rule(scratch, "hermes-agent") && rule(scratch, "sdk-cli"), "helper runs in a profile scratch folder")
    helperEventsExpect(rule("/" + "tmp/jobbot_claude_test", "sdk-cli"), "SDK one-shots are unchanged")
    helperEventsExpect(!rule(helperEventsHelperFolder, "cli") && !rule("/srv/accounts/a/work/builder", "cli"),
                       "a session the user started is always listed")
    helperEventsExpect(!ScannerDecisionRules.oneShotRunTakesAgentNumber(hasOwner: false, cwd: scratch, entrypoint: "hermes-agent")
                       && ScannerDecisionRules.oneShotRunTakesAgentNumber(hasOwner: true, cwd: scratch, entrypoint: "hermes-agent")
                       && ScannerDecisionRules.oneShotRunTakesAgentNumber(hasOwner: false, cwd: "/" + "tmp/sdk", entrypoint: "sdk-cli"),
                       "only an unowned Hermes helper run is left out without an SDK agent number")
    helperEventsExpect(!ScannerDecisionRules.runFollowsTranscriptRotation(cwd: scratch, entrypoint: "hermes-agent")
                       && ScannerDecisionRules.runFollowsTranscriptRotation(cwd: "/srv/accounts/a/work/builder", entrypoint: "cli"),
                       "a helper run never follows /clear rotation onto another transcript")
}

private func testTheScannerAndTheCollectorUseTheOneRule() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func read(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let scanner = read("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    let collector = read("Sources/VisualizerCollectorKit/ClaudeCodeCollector.swift")
    helperEventsExpect(!scanner.isEmpty && !collector.isEmpty, "SessionScanner.swift and ClaudeCodeCollector.swift are readable")
    func count(_ text: String, _ needle: String) -> Int { text.components(separatedBy: needle).count - 1 }

    // The one-second SDK pass, both pre-pass record reads, the main loop's
    // root decision and the dead-session pass.
    helperEventsExpect(count(scanner, "ScannerDecisionRules.isClaudeOneShotRun(") == 5,
                       "every Claude run decision in the scanner uses the one rule (found \(count(scanner, "ScannerDecisionRules.isClaudeOneShotRun(")))")
    helperEventsExpect(!scanner.contains("ScannerDecisionRules.isClaudeSdkTemporarySession("),
                       "no scanner site is left on the SDK-only rule")
    helperEventsExpect(scanner.contains("if isSyntheticSdkTempSession {\n                syntheticSdkTempSessions.append(session)"),
                       "a one-shot run leaves the roots before Recent Events, notifications and counts read them")
    helperEventsExpect(count(scanner, "ScannerDecisionRules.oneShotRunTakesAgentNumber(") == 2,
                       "both SDK agent numberings (full scan, one-second pass) use the shared numbering rule")
    helperEventsExpect(count(scanner, "ScannerDecisionRules.runFollowsTranscriptRotation(") == 1,
                       "the scanner's /clear rotation skips helper runs")

    helperEventsExpect(count(collector, "ScannerDecisionRules.isClaudeOneShotRun(") == 2,
                       "the Linux collector decides with the same rule")
    helperEventsExpect(collector.contains("ScannerDecisionRules.oneShotRunTakesAgentNumber(")
                       && collector.contains("ScannerDecisionRules.runFollowsTranscriptRotation("),
                       "the Linux collector numbers and rotates with the same rules")
    helperEventsExpect(!collector.contains("static func isOneShotRun("), "no collector-only copy of the rule")
}

func runHelperEvents157Tests() {
    testTheOneRule()
    testHelperRunsAreNotListedCountedOrAnnounced()
    testTheScannerAndTheCollectorUseTheOneRule()
    print("Helper runs (#157) checks passed")
}
