import XCTest
import Observation
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #127: the scanner asks for an export after every pass (up to once a
/// second). An export whose INPUTS did not change must not be projected,
/// JSON-encoded, rewritten, re-posted to every consumer or copied for Blob
/// World each time; a real change must still go out on the same pass, and a
/// running task's timer must keep advancing.
@MainActor
final class IdleExportPublicationTests: XCTestCase {
    private final class PostCount: @unchecked Sendable { var value = 0 }

    /// `second` moves the stamps a scan re-takes on every pass without
    /// anything having changed: the file age and Hermes's read time.
    private func row(working: Bool, second: Int = 0) -> ClaudeSession {
        let started = Date(timeIntervalSince1970: 1_794_550_000)
        var session = ClaudeSession(
            id: "idle-fixture", pid: 4242, cwd: "/fixture/project", startedAt: started,
            usage: nil, activeTime: 0, currentTaskStart: working ? started : nil,
            currentTaskIsActive: working, hasPendingToolCall: false,
            totalTokensConsumed: 1200, estimatedCostUSD: 0.01,
            weeklyTokensConsumed: 300, weeklyActiveTime: 0, weeklyCostUSD: 0.002,
            totalCacheCreation: 0, totalCacheRead: 0, totalInputTokens: 900, cacheVelocity: 0,
            hookBlockCount: 0, hookBlocks: [], isAlive: true, turns: [], subagents: [],
            toolCounts: [:], compactionCount: 0, contextVelocity: 0,
            longestTaskDuration: nil, jsonlLastModifiedAt: nil, jsonlFileAge: Double(second))
        session.sourceObservedAt = started.addingTimeInterval(TimeInterval(second))
        return session
    }

    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? ".build/test-scratch", isDirectory: true)
            .appendingPathComponent("idle-export-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func export(_ exporter: ExternalStateExporter, _ session: ClaudeSession) {
        let zero = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        exporter.export(claudeSessions: [session], codexSessions: [], claudeRateLimits: nil, codexRateLimits: nil,
                        claudeWeekly: zero, codexWeekly: zero)
    }

    func testUnchangedExportsAreNeitherBuiltNorPublishedEveryPass() throws {
        let root = try scratch()
        let output = root.appendingPathComponent("state.json")
        let blob = root.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: output, blobWorldOutputURL: blob, skipsUnchangedExports: true)
        let posts = PostCount()
        let token = NotificationCenter.default.addObserver(forName: ExternalStateExporter.didPublish, object: nil, queue: nil) { _ in
            posts.value += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // Twenty passes of an unchanged Mac (well inside the 10 s heartbeat),
        // each with fresh read stamps.
        for second in 0..<20 { export(exporter, row(working: false, second: second)) }
        XCTAssertEqual(posts.value, 1, "an unchanged export is posted once, not once per pass")
        XCTAssertEqual(exporter.buildCount, 1, "rows were projected and JSON-encoded once, not once per pass")
        XCTAssertEqual(exporter.inputKeyCount, 20, "each pass costs only the input fingerprint")
        let first = try Data(contentsOf: output)
        let firstNamed = try namedExport(from: output)
        XCTAssertEqual(try Data(contentsOf: blob), firstNamed, "Blob World's copy is the same generation with names restored")

        // A real change is built and published on the same pass.
        export(exporter, row(working: true))
        XCTAssertEqual(posts.value, 2)
        XCTAssertEqual(exporter.buildCount, 2)
        let changed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
        XCTAssertEqual((changed["sessions"] as? [[String: Any]])?.first?["status"] as? String, "working")
        XCTAssertNotEqual(try Data(contentsOf: output), first)
        XCTAssertEqual(try Data(contentsOf: blob), try namedExport(from: output))

        // A working session's run timer is read from the clock: it is built
        // every pass so the timer keeps advancing.
        for _ in 0..<3 { export(exporter, row(working: true)) }
        XCTAssertEqual(exporter.buildCount, 5, "a running task's export is built on every pass")
        XCTAssertEqual(posts.value, 5)
    }

    func testAnExporterWithItsOwnFileStillBuildsAndPublishesEveryCallByDefault() throws {
        let root = try scratch()
        let exporter = ExternalStateExporter(outputURL: root.appendingPathComponent("state.json"),
                                             blobWorldOutputURL: root.appendingPathComponent("blob.json"))
        let posts = PostCount()
        let token = NotificationCenter.default.addObserver(forName: ExternalStateExporter.didPublish, object: nil, queue: nil) { _ in
            posts.value += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }
        for _ in 0..<3 { export(exporter, row(working: false)) }
        XCTAssertEqual(posts.value, 3, "tests that read the file after each export keep their behaviour")
        XCTAssertEqual(exporter.buildCount, 3)
        XCTAssertEqual(exporter.inputKeyCount, 0, "an ungated exporter computes no fingerprint")
    }

    func testCompleteStoredFieldGateRetainsEveryRealSessionTransition() {
        let started = row(working: false).startedAt
        let child = SubagentInfo(id: "child-1", displayName: "child", description: "", subagentType: "task",
                                 model: "claude-opus-4-6", tokenCount: 5, estimatedCostUSD: 0, isActive: true,
                                 startDate: started, lastActiveDate: started, didComplete: false)
        func fixture(_ second: Int, change: (inout ClaudeSession) -> Void = { _ in }) -> ClaudeSession {
            var session = row(working: false, second: second)
            session.usage = TokenUsage(inputTokens: 100, cacheCreationInputTokens: 20, cacheReadInputTokens: 30,
                                      outputTokens: 10, model: "claude-opus-4-6")
            session.hookBlockCount = 1
            session.hookBlocks = [HookBlockEntry(timestamp: started, cwd: "/fixture/project", description: "blocked")]
            session.subagents = [child]
            session.toolCounts = ["bash": 2]
            session.labelOrdinal = second.isMultiple(of: 2) ? nil : 2
            change(&session)
            return session
        }
        let volatile = SessionScanner.scanVolatileFields
        let labels = Set(Mirror(reflecting: fixture(0)).children.compactMap(\.label))
        XCTAssertTrue(volatile.isSubset(of: labels))
        XCTAssertGreaterThan(labels.count, 60)
        var gate = ScanPublicationGate(ignoring: volatile)
        var assignments = 0
        for scan in 0..<20 { if gate.admit([fixture(scan * 3)]) { assignments += 1 } }
        XCTAssertEqual(assignments, 1)
        XCTAssertEqual(gate.skippedCount, 19)

        let transitions: [(String, (inout ClaudeSession) -> Void)] = [
            ("status", { $0.currentTaskIsActive = true; $0.currentTaskStart = started }),
            ("process liveness", { $0.isAlive = false }),
            ("process id", { $0.pid = 4243 }),
            ("runtime model", { $0.runtimeModel = "model-b" }),
            ("runtime provider", { $0.runtimeProvider = "provider-b" }),
            ("usage model", { $0.usage = TokenUsage(inputTokens: 100, cacheCreationInputTokens: 20, cacheReadInputTokens: 30, outputTokens: 10, model: "claude-sonnet-4-6") }),
            ("usage tokens", { $0.usage = TokenUsage(inputTokens: 101, cacheCreationInputTokens: 20, cacheReadInputTokens: 30, outputTokens: 10, model: "claude-opus-4-6") }),
            ("total tokens", { $0.totalTokensConsumed += 1 }),
            ("weekly tokens", { $0.weeklyTokensConsumed += 1 }),
            ("cost", { $0.estimatedCostUSD += 0.0001 }),
            ("weekly cost", { $0.weeklyCostUSD += 0.0001 }),
            ("children", { $0.subagents[0].isActive = false }),
            ("a new child", { $0.subagents.append(SubagentInfo(id: "child-2", displayName: "child", description: "", subagentType: "task", model: "", tokenCount: 0, estimatedCostUSD: 0, isActive: true, startDate: started, lastActiveDate: started, didComplete: false)) }),
            ("end time", { $0.endedAt = started }),
            ("a completed turn", { $0.turns.append(TurnInfo(startDate: started, durationMs: 9)) }),
            ("active tools", { $0.activeTools = ["bash"] }),
            ("last activity", { $0.lastEntryDate = started }),
            ("goal", { $0.goalActive = true }),
            ("accomplished stamp", { $0.accomplishedAt = started }),
            ("conversation title", { $0.hermesConversationTitle = "renamed" }),
            ("background task", { $0.backgroundTasks = [BackgroundTaskInfo(id: "t", kind: "shell", label: "swift", description: nil, startedAt: started)] }),
            ("api calls", { $0.apiCallCount += 1 }),
            ("hook block", { $0.hookBlocks[0] = HookBlockEntry(timestamp: started, cwd: "/fixture/project", description: "blocked again") }),
            ("tool counts", { $0.toolCounts["bash"] = 3 }),
        ]
        XCTAssertEqual(transitions.count, 24)
        for (name, change) in transitions {
            var g = ScanPublicationGate(ignoring: volatile)
            XCTAssertTrue(g.admit([fixture(0)]), name)
            XCTAssertFalse(g.admit([fixture(3)]), name)
            XCTAssertTrue(g.admit([fixture(6, change: change)]), name)
            XCTAssertFalse(g.admit([fixture(9, change: change)]), name)
        }
    }

    private final class Count: @unchecked Sendable { var value = 0 }
    private enum SimulationEnd: Error { case reachedLimit }

    /// Drives the production async loop without wall-time waits. Each sleep is
    /// an actual scheduled wake; Observation counts actual `now` publications.
    private func simulate(_ clock: SessionDisplayClockSource, plan: SessionDisplayClockPlan,
                          seconds: TimeInterval) async -> (wakes: [Date], publications: Int) {
        var now = clock.now
        let limit = now.addingTimeInterval(seconds)
        var wakes: [Date] = []
        let publications = Count()
        await clock.run(plan, date: { now }, sleepUntil: { deadline in
            guard deadline <= limit else { throw SimulationEnd.reachedLimit }
            withObservationTracking { _ = clock.now } onChange: { publications.value += 1 }
            wakes.append(deadline)
            now = deadline
        })
        return (wakes, publications.value)
    }

    func testIdleClockHasZeroWakesAndPublicationsOverOneMinute() async {
        let start = Date(timeIntervalSince1970: 1_794_550_000)
        let clock = SessionDisplayClockSource(now: start)
        let result = await simulate(clock, plan: .init(), seconds: 60)
        XCTAssertEqual(result.wakes.count, 0)
        XCTAssertEqual(result.publications, 0)
        XCTAssertNil(SessionDisplayClockPlan().nextWake(after: start.addingTimeInterval(60)))
    }

    func testRunningTimerPublishesAtScanCadenceAndDisplayedDurationAdvances() async throws {
        let session = row(working: true)
        let start = session.startedAt.addingTimeInterval(10)
        let clock = SessionDisplayClockSource(now: start)
        XCTAssertEqual(ClaudeSession.formatDuration(try XCTUnwrap(session.currentTaskDuration(at: clock.now))), "10s")
        let result = await simulate(clock, plan: .init(interval: 3), seconds: 60)
        XCTAssertEqual(result.wakes.count, 20)
        XCTAssertEqual(result.publications, 20)
        XCTAssertEqual(ClaudeSession.formatDuration(try XCTUnwrap(session.currentTaskDuration(at: clock.now))), "1m 10s")
        XCTAssertEqual(ClaudeSession.formatDuration(session.duration(at: clock.now)), "1m 10s")
    }

    func testExistingOneSecondTimerCadenceIsRetained() async {
        let clock = SessionDisplayClockSource(now: row(working: true).startedAt)
        let result = await simulate(clock, plan: .init(interval: 1), seconds: 10)
        XCTAssertEqual(result.wakes.count, 10)
        XCTAssertEqual(result.publications, 10)
    }

    func testHookExpiryPublishesExactlyOnceThenStops() async throws {
        var session = row(working: false)
        let start = session.startedAt
        session.hookBlocks = [HookBlockEntry(timestamp: start.addingTimeInterval(-290), cwd: "/fixture", description: "blocked")]
        let expiry = try XCTUnwrap(session.hookExpiry)
        let clock = SessionDisplayClockSource(now: start)
        XCTAssertTrue(session.hasRecentHook(at: clock.now))
        let result = await simulate(clock, plan: .init(deadlines: [expiry]), seconds: 60)
        XCTAssertEqual(result.wakes, [start.addingTimeInterval(10)])
        XCTAssertEqual(result.publications, 1)
        XCTAssertFalse(session.hasRecentHook(at: clock.now))
        XCTAssertNil(SessionDisplayClockPlan(deadlines: [expiry]).nextWake(after: clock.now))
    }

    func testDeadlinesRescheduleDeduplicateAndIgnoreExpiredHooks() async {
        let start = row(working: false).startedAt
        let clock = SessionDisplayClockSource(now: start)
        let result = await simulate(clock, plan: .init(deadlines: [start.addingTimeInterval(-1),
            start.addingTimeInterval(5), start.addingTimeInterval(5), start.addingTimeInterval(12)]), seconds: 60)
        XCTAssertEqual(result.wakes, [start.addingTimeInterval(5), start.addingTimeInterval(12)])
        XCTAssertEqual(result.publications, 2)
    }

    func testStoppingTimerHasNoSubsequentWakeAndEndedDurationIsFixed() async {
        var session = row(working: true)
        let clock = SessionDisplayClockSource(now: session.startedAt)
        _ = await simulate(clock, plan: .init(interval: 3), seconds: 6)
        session.endedAt = clock.now
        let result = await simulate(clock, plan: .init(), seconds: 60)
        XCTAssertEqual(result.wakes.count, 0)
        XCTAssertEqual(result.publications, 0)
        XCTAssertEqual(session.duration(at: clock.now.addingTimeInterval(60)), 6)
    }

    func testQuotaCountdownClockPublishesOnlyAtLabelBoundariesAndStops() async {
        let reset = t0.addingTimeInterval(150)
        let clock = SessionDisplayClockSource(now: t0)
        let result = await simulate(clock, plan: .init(quotaLabels: .init(resets: [reset])), seconds: 300)
        XCTAssertEqual(result.wakes.count, 3, "30s, 90s, then reset; not a one-second global tick")
        XCTAssertEqual(result.publications, 3)
        XCTAssertEqual(result.wakes.last, reset)
        XCTAssertNil(SessionDisplayClockPlan(quotaLabels: .init(resets: [reset])).nextWake(after: reset))
    }

    func testRetainedQuotaAgeClockPublishesAtMinuteCadence() async {
        let clock = SessionDisplayClockSource(now: t0)
        let result = await simulate(clock, plan: .init(quotaLabels: .init(relativeAgeStarts: [.distantPast])), seconds: 180)
        XCTAssertEqual(result.wakes, [60.0, 120, 180].map { t0.addingTimeInterval($0) })
        XCTAssertEqual(result.publications, 3)
    }

    func testDelayedQuotaLabelTaskCatchesUpBeforeItsNextMinute() async {
        let clock = SessionDisplayClockSource(now: t0)
        _ = clock.evaluationTime(wall: t0)
        let result = await start(clock, plan: .init(quotaLabels: .init(resets: [t0.addingTimeInterval(150)])),
                                 wall: t0.addingTimeInterval(31), seconds: 1)
        XCTAssertEqual(result.publications, 1)
        XCTAssertTrue(result.sleeps.isEmpty)
        XCTAssertEqual(clock.now, t0.addingTimeInterval(31))
    }

    // MARK: A deadline crossed between the leaf's evaluation and its task's start

    private let t0 = Date(timeIntervalSince1970: 1_794_560_000)

    /// The review's roster: an available row whose only risk is a hook that
    /// expires at `expiry`, and a working row.
    private func hookRoster(expiry: Date) -> [CompactRosterOrder.Entry] {
        func entry(_ name: String, working: Bool, hook: Bool) -> CompactRosterOrder.Entry {
            .init(isAlive: true, isCritical: false, contextFraction: 0.4, cacheVelocity: 0,
                  latestHookAt: hook ? expiry.addingTimeInterval(-HookBlockEntry.recentThreshold) : nil,
                  currentTaskIsActive: working, activeAgentCount: 0,
                  runTimerStart: working ? t0.addingTimeInterval(-60) : nil,
                  startedAt: t0.addingTimeInterval(-600), endedAt: nil, displayName: name)
        }
        return [entry("hook", working: false, hook: true), entry("working", working: true, hook: false)]
    }

    private func order(_ rows: [CompactRosterOrder.Entry], at date: Date) -> [String] {
        CompactRosterOrder.order(rows, at: date).map { rows[$0].displayName }
    }

    /// Runs the production loop as the leaf's task would: the wall clock reads
    /// `wall` at the task's start; each sleep jumps to its deadline. A
    /// publication is a change of the clock's published `now`, counted at
    /// each sleep and at the end (every publication changes it to a new date,
    /// and the loop publishes at most once between two sleeps).
    private func start(_ clock: SessionDisplayClockSource, plan: SessionDisplayClockPlan, wall: Date,
                       seconds: TimeInterval = 60) async -> (sleeps: [Date], publications: Int) {
        var current = wall
        let limit = wall.addingTimeInterval(seconds)
        var sleeps: [Date] = []
        var publications = 0
        var seen = clock.now
        func observe() { if clock.now != seen { publications += 1; seen = clock.now } }
        await clock.run(plan, date: { current }, sleepUntil: { deadline in
            observe()
            guard deadline <= limit else { throw SimulationEnd.reachedLimit }
            sleeps.append(deadline)
            current = deadline
        })
        observe()
        return (sleeps, publications)
    }

    /// The review's reproduction: the roster is rendered at t0 (hook first),
    /// and its task starts after the hook has expired. The roster must
    /// catch up with exactly one publication, then show the fresh order.
    func testDelayedTaskStartCatchesUpADeadlineCrossedAfterTheEvaluation() async {
        let expiry = t0.addingTimeInterval(1)
        let rows = hookRoster(expiry: expiry)
        let clock = SessionDisplayClockSource(now: t0)
        XCTAssertEqual(order(rows, at: clock.evaluationTime(wall: t0)), ["hook", "working"])
        let result = await start(clock, plan: .init(deadlines: CompactRosterOrder.deadlines(rows)),
                                 wall: expiry.addingTimeInterval(0.01))
        XCTAssertEqual(result.publications, 1)
        XCTAssertEqual(result.sleeps, [])
        XCTAssertEqual(order(rows, at: clock.evaluationTime(wall: expiry.addingTimeInterval(0.01))),
                       ["working", "hook"])
        XCTAssertEqual(clock.now, expiry.addingTimeInterval(0.01))
    }

    /// A restart for a new plan: the leaf evaluated the new plan at t0 + 1 and
    /// the replacement task begins after that plan's deadline.
    func testRestartedTaskCatchesUpADeadlineCrossedAfterTheNewEvaluation() async {
        let expiry = t0.addingTimeInterval(5)
        let rows = hookRoster(expiry: expiry)
        let clock = SessionDisplayClockSource(now: t0)
        // The first task is cancelled by the plan change before it wakes.
        let first = await start(clock, plan: .init(deadlines: [t0.addingTimeInterval(30)]), wall: t0, seconds: 1)
        XCTAssertEqual(first.publications, 0)
        XCTAssertEqual(order(rows, at: clock.evaluationTime(wall: t0.addingTimeInterval(1))), ["hook", "working"])
        let second = await start(clock, plan: .init(deadlines: CompactRosterOrder.deadlines(rows)),
                                 wall: expiry.addingTimeInterval(3))
        XCTAssertEqual(second.publications, 1)
        XCTAssertEqual(second.sleeps, [])
        XCTAssertEqual(order(rows, at: clock.now), ["working", "hook"])
        // A third start with the same evaluation in memory publishes nothing more.
        let third = await start(clock, plan: .init(deadlines: CompactRosterOrder.deadlines(rows)),
                                wall: expiry.addingTimeInterval(4))
        XCTAssertEqual(third.publications, 0)
    }

    /// Control: the catch-up publication does not stop later deadlines.
    func testCatchUpIsFollowedByTheNextFutureDeadline() async {
        let clock = SessionDisplayClockSource(now: t0)
        _ = clock.evaluationTime(wall: t0)
        let late = t0.addingTimeInterval(5), future = t0.addingTimeInterval(20)
        let result = await start(clock, plan: .init(deadlines: [late, future]), wall: t0.addingTimeInterval(6))
        XCTAssertEqual(result.sleeps, [future])
        XCTAssertEqual(result.publications, 2, "one catch-up publication, then the future deadline's own wake")
        XCTAssertEqual(clock.now, future)
    }

    /// Control: a clock with nothing to wake for publishes nothing, however
    /// late its task starts.
    func testIdleClockPublishesNothingEvenWhenStartedLate() async {
        let clock = SessionDisplayClockSource(now: t0)
        _ = clock.evaluationTime(wall: t0)
        let result = await start(clock, plan: .init(), wall: t0.addingTimeInterval(3_600))
        XCTAssertEqual(result.publications, 0)
        XCTAssertEqual(result.sleeps, [])
        XCTAssertEqual(clock.now, t0)
    }

    /// Control: a deadline that had already passed when the leaf evaluated was
    /// shown as expired; the task needs no extra publication for it.
    func testDeadlineAlreadyExpiredAtTheEvaluationNeedsNoPublication() async {
        let expiry = t0.addingTimeInterval(1)
        let rows = hookRoster(expiry: expiry)
        let clock = SessionDisplayClockSource(now: t0)
        XCTAssertEqual(order(rows, at: clock.evaluationTime(wall: expiry.addingTimeInterval(1))), ["working", "hook"])
        let result = await start(clock, plan: .init(deadlines: CompactRosterOrder.deadlines(rows)),
                                 wall: expiry.addingTimeInterval(2))
        XCTAssertEqual(result.publications, 0)
        XCTAssertEqual(result.sleeps, [])
        XCTAssertEqual(clock.now, t0)
    }

    /// Control: a deadline still ahead at the task's start fires once, as a
    /// normal wake, and not at the start.
    func testFutureDeadlineStillFiresOnce() async {
        let expiry = t0.addingTimeInterval(10)
        let clock = SessionDisplayClockSource(now: t0)
        _ = clock.evaluationTime(wall: t0)
        let result = await start(clock, plan: .init(deadlines: [expiry]), wall: t0.addingTimeInterval(2))
        XCTAssertEqual(result.sleeps, [expiry])
        XCTAssertEqual(result.publications, 1)
        XCTAssertEqual(clock.now, expiry)
    }

    @Observable fileprivate final class Roster { var sessions: [ClaudeSession] = [] }

    func testUnchangedScansPublishNoArraysWhileTheClockAdvances() async {
        let session = row(working: true)
        let roster = Roster()
        var gate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)
        XCTAssertTrue(gate.admit([session]))
        roster.sessions = [session]
        let arrays = Count()
        withObservationTracking { _ = roster.sessions } onChange: { arrays.value += 1 }
        let clock = SessionDisplayClockSource(now: session.startedAt)
        var now = clock.now
        let limit = now.addingTimeInterval(60)
        await clock.run(.init(interval: 3), date: { now }, sleepUntil: { deadline in
            guard deadline <= limit else { throw SimulationEnd.reachedLimit }
            now = deadline
            if gate.admit([session]) { roster.sessions = [session] }
        })
        XCTAssertEqual(gate.skippedCount, 20)
        XCTAssertEqual(arrays.value, 0, "the view clock never republishes provider arrays")
        XCTAssertEqual(session.currentTaskDuration(at: clock.now), 60)
    }
}
