import Foundation
import ClaudeVisualizerCore

// Issue #127: installed 1.5.18 averaged ~50% of a core (app + WebKit helpers)
// with nothing changing. Unchanged inputs must cause no downstream work: an
// unchanged export is not projected, encoded, rewritten or re-posted once a
// second, a full scan that found nothing new does not reassign the observed
// session arrays, the Hermes scan spawns no `/usr/bin/sqlite3` child for a
// database whose stamp did not move, the dashboard is not re-evaluated every
// second for the peer rows' clocks, and Blob World does not rebuild an
// unchanged world every poll.
// The Core gates are tested on Linux (Tests/CollectorLinuxTests/
// LinuxPublicationGateTests.swift, LinuxIdleWorkRulesTests.swift), the exporter
// in PeerSessionViewTests/IdleExportPublicationTests.swift and the page in
// Tests/BlobWorldWeb/Client.test.js; this file checks Core gates and app wiring.
// Real ClaudeSession checks belong in PeerSessionViewTests (the regression
// executable intentionally has no dependency on the app-only model/scanner).

private func idleExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: idle CPU (#127): \(message)\n", stderr)
        exit(1)
    }
}

private let idleStart = Date(timeIntervalSince1970: 1_794_560_000)

private func testIdleCoreGatesCountWorkOnAnUnchangedFixture() {
    // Export pipeline: admission runs before projection and encoding.
    var pipeline = ExternalStatePublicationPipeline()
    var built = 0
    var published = 0
    for second in 0..<60 {
        let data = pipeline.produce(now: idleStart.addingTimeInterval(TimeInterval(second)),
                                    inputKey: { [1, 2, 3] }, build: { built += 1; return Data("x".utf8) })
        if data != nil { published += 1 }
    }
    idleExpect(built == 6 && published == 6 && pipeline.keyedCount == 60,
               "one minute of unchanged inputs builds and publishes the 10 s heartbeat only (built \(built), published \(published); was 60)")
    idleExpect(pipeline.produce(now: idleStart.addingTimeInterval(60.5), inputKey: { [1, 2, 4] }, build: { Data("y".utf8) }) != nil,
               "a changed input builds on the same pass")

    var cache = StampedReadCache<String, Int>()
    var reads = 0
    for _ in 0..<20 { _ = cache.value(stamp: { "unchanged" }, read: { reads += 1; return reads }) }
    idleExpect(reads == 1, "twenty three-second scans of an unchanged database read it once (got \(reads), was 20)")
    idleExpect(cache.value(stamp: { "written" }, read: { reads += 1; return reads }) == 2, "a moved stamp reads again at once")
}

private func testIdleAppIsWiredThroughTheGates() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }

    let exporter = source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    idleExpect(exporter.contains("(skipsUnchangedExports ?? (outputURL == nil)) ? ExternalStatePublicationPipeline() : nil"),
               "the app's own exporter (no injected file) skips unchanged exports")
    if let build = exporter.range(of: "let build: () -> Data? = { [self] in"),
       let encoder = exporter.range(of: "let encoder = JSONEncoder()"),
       let key = exporter.range(of: "let inputKey: () -> [UInt8]? = { [self] in"),
       let produce = exporter.range(of: "publicationPipeline?.produce(now: now, inputKey: inputKey, build: build)"),
       let post = exporter.range(of: "name: Self.didPublish, object: nil,"),
       let write = exporter.range(of: "try? SecureAtomicFileWriter.write(sharedData, to: outputURL, createPrivateParent: true)") {
        idleExpect(build.lowerBound < encoder.lowerBound && encoder.lowerBound < key.lowerBound,
                   "row projection and JSON encoding live inside the closure the pipeline admits")
        idleExpect(key.lowerBound < produce.lowerBound && produce.lowerBound < post.lowerBound && produce.lowerBound < write.lowerBound,
                   "admission runs before the notification and both file writes")
    } else {
        idleExpect(false, "the exporter builds through ExternalStatePublicationPipeline")
    }
    idleExpect(!exporter.contains("ExternalStateContent") && !exporter.contains("publicationGate"),
               "no post-encoding comparison remains in the exporter")
    // Every parameter of `export(...)` is part of the input fingerprint.
    if let signature = exporter.range(of: "    func export(\n"),
       let end = exporter.range(of: ") {\n        let now = Date()", range: signature.upperBound..<exporter.endIndex),
       let keyStart = exporter.range(of: "let inputKey: () -> [UInt8]? = { [self] in") {
        let parameters = exporter[signature.upperBound..<end.lowerBound]
            .split(separator: "\n")
            .filter { $0.contains(":") }
            .compactMap { $0.split(separator: ":").first.map { String($0).trimmingCharacters(in: .whitespaces) } }
        let keyBody = exporter[keyStart.lowerBound...]
        for name in parameters {
            idleExpect(keyBody.contains("\(name) as Any"), "export parameter `\(name)` is part of the input fingerprint")
        }
        idleExpect(parameters.count == 26, "found the 26 export parameters (\(parameters.count))")
        idleExpect(keyBody.contains("ProviderOrder.stored().exportKeys as Any"),
                   "the stored provider order, which the export reads itself, is part of the input fingerprint")
    } else {
        idleExpect(false, "found the export signature")
    }

    let scanner = source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    for (assignment, rows, gate) in [("sessions = activeSessions", "activeSessions", "claudeScanGate"),
                                      ("codexSessions = visibleSessions", "visibleSessions", "codexScanGate"),
                                      ("opencodeSessions = visibleSessions", "visibleSessions", "opencodeScanGate"),
                                      ("hermesSessions = visibleSessions", "visibleSessions", "hermesScanGate")] {
        idleExpect(scanner.contains("if \(gate).admit(\(rows)) { \(assignment) }"),
                   "`\(assignment)` happens only when \(gate) admits the rows")
        idleExpect(!scanner.contains("\n        \(assignment)\n"), "no unguarded `\(assignment)` remains")
    }
    idleExpect(scanner.contains("exportRows(sessions)") && scanner.contains("exportRows(hermesSessions)"),
               "the export carries the freshest read time even when the observed rows were left alone")

    let hermes = source("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift")
    idleExpect(hermes.contains("? sharedRoutingRead.value(")
               && hermes.contains("stamp: { Self.ledgerSourceGeneration(databaseURL: sharedRoutingURL) },"),
               "the shared routing index is read only when the root database's stamp moves")
    idleExpect(hermes.components(separatedBy: "SQLiteBridge.query(databaseURL: sharedRoutingURL").count == 2,
               "the shared routing index has exactly one read path, inside the stamped cache")
    idleExpect(hermes.contains("var cache = legacyRoutingReadByProfile[profileName] ?? StampedReadCache()")
               && hermes.contains("stamp: { Self.ledgerSourceGeneration(databaseURL: databaseURL) },"),
               "each profile's legacy routing table is behind the same stamp")
    idleExpect(hermes.contains("HermesIncrementalWeekTurns(cursor: sessionCursor(profileName))")
               && hermes.contains("reader.read(databaseURL: databaseURL, weekStart: weekStart, weekEnd: weekEnd, now: now)"),
               "the weekly turn count is reused while its database is unchanged")
    // #150 round 5: records and weekly turns share one cursor per profile;
    // each acknowledges only its own view.
    idleExpect(hermes.contains("cursor.view(for: .display, databaseURL: databaseURL, now: now,")
               && hermes.contains("cursor.isSettled(.display, at: now)")
               && hermes.contains("cursor.acknowledge(batch)")
               && !hermes.contains("HermesSessionReadCursor()"),
               "the display scan uses the profile's shared session cursor")
    idleExpect(hermes.contains("SourceFileStamp.databaseGeneration(databaseURL)"),
               "the scan and the tests use one database stamp rule")

    let dashboard = source("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift")
    idleExpect(!dashboard.contains("Timer.publish(every: 1") && !dashboard.contains("peerTick"),
               "no once-a-second @State tick re-evaluates the whole dashboard")
    for file in ["SessionRowView.swift", "CompactSessionRowView.swift", "DetailSessionRowView.swift"] {
        let row = source("visualizer/visualizer/ClaudeVisualizer/Views/" + file)
        idleExpect(row.contains("SessionDisplayClock("), "\(file) owns scoped timer/deadline invalidation")
        idleExpect(row.contains("hasRecentHook(at: now)"), "\(file) evaluates hook expiry with the observed date")
        idleExpect(row.contains("currentTaskDuration(at: now)") || row.contains("duration(at: now)"),
                   "\(file) evaluates elapsed time with the observed date")
        idleExpect(!row.contains("Date().timeIntervalSince(last.timestamp)"), "\(file) has no unobserved hook clock")
    }
    for file in ["DetailWindowView.swift", "DashboardOverviewView.swift"] {
        let view = source("visualizer/visualizer/ClaudeVisualizer/Views/" + file)
        idleExpect(view.contains("SessionDisplayClock(deadlines:")
                   && view.contains("dashboardAlerts(for: scanner, now: now)"), "\(file) expires alerts in a scoped leaf")
        idleExpect(!view.contains("dashboardAlerts(for: scanner)"), "\(file) does not compute alerts outside the clock")
    }
    // Review 3 (PR #128): a peer row ticks only while it shows elapsed time,
    // and the compact roster's risk order is re-sorted at hook expiry inside
    // its own deadline clock. Behaviour: CollectorLinuxTests/
    // LinuxIdleRosterClockTests.swift and PeerSessionViewTests/
    // IdleDisplayClockMountTests.swift; this checks the dashboard uses them.
    for rule in ["compactRowShowsElapsedTime(aggregate, profileExpanded: expanded)",
                 "compactRowShowsElapsedTime(session, profileExpanded: nil)",
                 "detailedRowShowsElapsedTime(aggregate, profileExpanded: expanded)",
                 "detailedRowShowsElapsedTime(session, profileExpanded: nil)"] {
        idleExpect(dashboard.contains("PeerRowClock(showsElapsedTime: PeerRowClockRules.\(rule)) { now in"),
                   "the peer row clock for `\(rule)` is chosen by PeerRowClockRules")
    }
    idleExpect(dashboard.components(separatedBy: "PeerRowClock(").count == 5 && !dashboard.contains("PeerRowClock {")
               && !dashboard.contains("TimelineView("),
               "no peer row keeps an unconditional periodic clock")
    idleExpect(dashboard.contains("return CompactRosterClock(sessions: sessions) { ordered in")
               && dashboard.contains("let localPlan = HermesProfilePresentation.plan(ordered)")
               && !dashboard.contains("compactSorted(") && !dashboard.contains("HookBlockEntry.recentThreshold"),
               "the compact roster is ordered inside its deadline clock, never at the parent's evaluation time")
    let clocks = source("visualizer/visualizer/ClaudeVisualizer/Views/DashboardAlerts.swift")
    idleExpect(clocks.contains("SessionDisplayClock(deadlines: CompactRosterOrder.deadlines(entries)) { now in")
               && clocks.contains("content(CompactRosterOrder.order(entries, at: now).map { sessions[$0] })"),
               "the roster clock wakes at the order's deadlines and sorts at the observed date")
    idleExpect(clocks.contains("SessionDisplayClock(interval: PeerRowClockRules.tickInterval(showsElapsedTime: showsElapsedTime))"),
               "a peer row without elapsed time gets no interval")
    idleExpect(clocks.contains("content(clock.evaluationTime())") && !clocks.contains("let initial = date()")
               && clocks.contains("let evaluated = max(now, wall)")
               // #181 adds an explicit calendar to this same catch-up gate.
               // Keep requiring the complete condition in either source tree.
               && clocks.range(of: #"if plan\.crossedDeadline\(evaluatedAt: evaluated, now: current(?:, calendar: calendar\(\))?\) \{"#,
                               options: .regularExpression) != nil
               && clocks.contains("DisplayClockCatchUp.crossedDeadline(deadlines, evaluatedAt: evaluatedAt, now: now)"),
               "a clock's start publishes only for a deadline crossed since its leaf last evaluated; its leaf reads the current time")

    let client = source("visualizer/visualizer/BlobWorldWeb/state/Client.js")
    idleExpect(client.contains("if (key === this.lastWorldKey) {") && client.contains("export function worldContentKey(world)"),
               "Blob World hands the scene only worlds that changed")
}

func runIdleCPU127Tests() {
    testIdleCoreGatesCountWorkOnAnUnchangedFixture()
    testIdleAppIsWiredThroughTheGates()
    print("Idle CPU (#127) checks passed")
}
