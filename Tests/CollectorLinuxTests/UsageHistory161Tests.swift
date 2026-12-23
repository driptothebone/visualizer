import XCTest
import ClaudeVisualizerCore
#if os(macOS)
@testable import ClaudeVisualizer
#endif

final class UsageHistory161Tests: XCTestCase {
    private let now = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(12 * 3600)
    private let source = HermesLedgerMeasurementSource.sessionModelUsage
    private func fixture(_ body: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vzh161-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("usage-ledger.db"), root.appendingPathComponent(UsageHistoryDocument.fileName))
    }
    private func add(_ ledger: URL, count: Int = 7, profiles: Bool = false, suffix: String = "a") throws {
        let store = try UsageLedgerStore(path: ledger.path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "fixture", createdAtMs: 0)
        var facts: [UsageLedgerFact] = []
        for i in 0..<count {
            let day = profiles ? "2026-11-14" : AccountingCalendar.dayKey("2026-11-14", shiftedByDays: -i)!
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
            facts.append(.init(installationID: "local", measurementSource: source, sourceEventID: "\(suffix)-\(i)", sourceRevision: 0,
                harness: .hermes, profileID: profiles ? "profile-\(i)" : "builder", childSessionID: "\(suffix)-\(i)",
                provider: "fixture", model: "fixture", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: day, counts: .init(totalTokens: 100),
                money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1_000_000))], sourceAtMs: ms, observedAtMs: ms))
        }
        _ = try store.apply(facts: facts)
    }
    private func response(_ history: URL) -> DashboardLocalHTTP.Response {
        DashboardLocalHTTP.respond(to: Data("GET /api/usage-history HTTP/1.1\r\nHost: localhost:8077".utf8),
            peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil }, historySnapshot: { DashboardLocalHTTPServer.readHistorySnapshot(history) })
    }
    func testTodayAndSevenDayTotalsReachRouteAndAnalyticsWithinCadence() throws {
        try fixture { ledger, history in
            try add(ledger)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            let result = response(history)
            XCTAssertEqual(result.status, 200)
            let analytics = try DesktopUsageAnalytics(data: result.body)
            XCTAssertEqual(analytics.lastDay, "2026-11-14")
            XCTAssertEqual(analytics.present(.init(), now: now).rangeTotal, 7)
            let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
            defer { store.close() }
            let collected = try UsageHistoryCollector.collect(store: store, measurementSources: [source], fromDay: "2026-11-08", toDay: "2026-11-14")
            let expected = collected.dayModelCells.reduce(Int64(0)) { $0 + $1.metrics.subscriptionEquivalentMicros }
            XCTAssertEqual(analytics.present(.init(), now: now).rangeTotal, Double(expected) / 1_000_000)
            try add(ledger, count: 1, suffix: "new")
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(59)))
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(60)))
            XCTAssertEqual(try DesktopUsageAnalytics(data: response(history).body).present(.init(), now: now).rangeTotal, 8)
        }
    }
    func testHundredUnchangedRoundsDoNoReadsBuildsOrWrites() throws {
        try fixture { ledger, history in
            try add(ledger)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            let bytes = try Data(contentsOf: history)
            let stamp = try FileManager.default.attributesOfItem(atPath: history.path)[.modificationDate] as? Date
            // Inside one accounting hour (#150: the document carries the hour,
            // so the next hour is a real change and is covered below).
            for i in 1...100 { XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(Double(i * 30)))) }
            XCTAssertEqual(lane.readCount, 1); XCTAssertEqual(lane.buildCount, 1); XCTAssertEqual(lane.writeCount, 1)
            XCTAssertEqual(try Data(contentsOf: history), bytes)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: history.path)[.modificationDate] as? Date, stamp)
            // The next accounting hour publishes once, then is quiet again.
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(3600)))
            for i in 1...100 { XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(3600 + Double(i * 30)))) }
            XCTAssertEqual(lane.buildCount, 2); XCTAssertEqual(lane.writeCount, 2)
        }
    }
    func testWriteFailureSurfacesAndRetriesWithoutAnotherCommit() throws {
        try fixture { ledger, history in
            try add(ledger)
            var writes = 0
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source], write: { data, url in
                writes += 1
                if writes == 1 { throw CocoaError(.fileWriteNoPermission) }
                try SecureAtomicFileWriter.write(data, to: url)
            })
            XCTAssertFalse(lane.refresh(now: now)); XCTAssertNotNil(lane.lastFailure)
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(4))); XCTAssertEqual(writes, 1)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(5))); XCTAssertNil(lane.lastFailure)
            XCTAssertEqual(response(history).status, 200); XCTAssertEqual(writes, 2)
        }
    }
    func testStaleDocumentIsExplicitOnRouteAndNativeDecoder() throws {
        try fixture { ledger, history in
            try add(ledger)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            XCTAssertFalse(try DesktopUsageAnalytics(data: response(history).body).isStale)
            try add(ledger, count: 1, suffix: "changed")
            let data = response(history).body
            XCTAssertEqual(response(history).status, 200)
            XCTAssertTrue(try DesktopUsageAnalytics(data: data).isStale)
            XCTAssertThrowsError(try UsageHistoryPublication.validated(Data(contentsOf: history), ledgerURL: ledger, historyURL: history))
        }
    }
    /// Fractional mtimes whose seconds-as-Double text differs between Swift and
    /// Python. Mirrors `FRACTIONAL_MTIME_NS` in dashboard/test_server.py.
    private let fractionalMtimesNs: [Int64] = [1794683000000100001, 1794683000123456789, 1794683000999999999, 1794683001000000001]
    private func setMtime(_ url: URL, ns: Int64) throws {
        var times = [timespec(tv_sec: Int(ns / 1_000_000_000), tv_nsec: Int(ns % 1_000_000_000)),
                     timespec(tv_sec: Int(ns / 1_000_000_000), tv_nsec: Int(ns % 1_000_000_000))]
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, &times, 0), 0)
    }
    private func identity(_ url: URL, ns: Int64) -> String {
        var info = stat()
        XCTAssertEqual(stat(url.path, &info), 0)
        return "\(info.st_ino):\(info.st_size):\(ns)"
    }
    func testLedgerStampIsIntegerNanosecondsForFractionalMtimes() throws {
        try fixture { ledger, history in
            let wal = URL(fileURLWithPath: ledger.path + "-wal")
            for ns in fractionalMtimesNs {
                try Data("fixture ledger revision one".utf8).write(to: ledger)
                try setMtime(ledger, ns: ns)
                try? FileManager.default.removeItem(at: wal)
                // The exact text the Python dashboard compares against its own `st_mtime_ns`.
                XCTAssertEqual(try UsageHistoryPublication.ledgerStamp(ledger), identity(ledger, ns: ns) + "|none", "mtime \(ns)")
                try Data("wal frames".utf8).write(to: wal)
                try setMtime(wal, ns: ns + 7)
                XCTAssertEqual(try UsageHistoryPublication.ledgerStamp(ledger),
                               identity(ledger, ns: ns) + "|" + identity(wal, ns: ns + 7), "mtime \(ns) with WAL")
                // A one-nanosecond change in either file changes the stamp.
                let before = try UsageHistoryPublication.ledgerStamp(ledger)
                try setMtime(wal, ns: ns + 8)
                XCTAssertNotEqual(try UsageHistoryPublication.ledgerStamp(ledger), before)
                try setMtime(wal, ns: ns + 7)
                XCTAssertEqual(try UsageHistoryPublication.ledgerStamp(ledger), before)
                try setMtime(ledger, ns: ns + 1)
                XCTAssertNotEqual(try UsageHistoryPublication.ledgerStamp(ledger), before)
            }
        }
    }
    func testUnchangedFractionalMtimeFilesStayCurrentAndChangesGoStale() throws {
        try fixture { ledger, history in
            try add(ledger)
            let ns = fractionalMtimesNs[0]
            try setMtime(ledger, ns: ns)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            let stampOfDocument = try (JSONSerialization.jsonObject(with: Data(contentsOf: history)) as? [String: Any])?["ledgerStamp"] as? String
            XCTAssertEqual(stampOfDocument, try UsageHistoryPublication.ledgerStamp(ledger))
            XCTAssertNoThrow(try UsageHistoryPublication.validated(Data(contentsOf: history), ledgerURL: ledger, historyURL: history))
            XCTAssertFalse(try DesktopUsageAnalytics(data: response(history).body).isStale)
            try setMtime(ledger, ns: ns + 1)
            XCTAssertThrowsError(try UsageHistoryPublication.validated(Data(contentsOf: history), ledgerURL: ledger, historyURL: history))
            XCTAssertTrue(try DesktopUsageAnalytics(data: response(history).body).isStale)
        }
    }
    func testFrozenOctoberCopyNeverAppearsAsCurrentZero() throws {
        try fixture { ledger, history in
            try add(ledger, count: 0)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(-15 * 86400)))
            try add(ledger)
            let analytics = try DesktopUsageAnalytics(data: response(history).body)
            XCTAssertTrue(analytics.isStale)
            XCTAssertEqual(analytics.present(.init(), now: now).rangeTotal, 0)
            XCTAssertTrue(lane.refresh(now: now))
            let repaired = try DesktopUsageAnalytics(data: response(history).body)
            XCTAssertFalse(repaired.isStale)
            XCTAssertEqual(repaired.present(.init(), now: now).rangeTotal, 7)
        }
    }
    func testOptionalFilterBytesCannotFreezeCompleteAggregate() throws {
        try fixture { ledger, _ in
            try add(ledger)
            let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
            defer { store.close() }
            let full = try UsageHistoryDocument.build(store: store, measurementSources: [source], localMachineID: nil, now: now)
            let bounded = try UsageHistoryDocument.build(store: store, measurementSources: [source], localMachineID: nil, now: now, detailByteLimit: 1)
            // #170: only a history at its size bound can lose the choice
            // lists, and it says so; the totals never move.
            XCTAssertEqual(bounded.document["detailNotice"] as? String, UsageHistoryDocument.filterChoicesOverSizeNotice)
            XCTAssertEqual((bounded.document["filterChoices"] as? [String: Any])?.count, 0)
            // The three lists, and (#203) the days their recent usage covers.
            XCTAssertEqual(Set((full.document["filterChoices"] as? [String: Any])?.keys.map { $0 } ?? []),
                           ["tool", "hermes", "project", "recentFrom", "recentTo"])
            XCTAssertEqual(try DesktopUsageAnalytics(data: full.json).present(.init(), now: now).rangeTotal,
                           try DesktopUsageAnalytics(data: bounded.json).present(.init(), now: now).rangeTotal)
            XCTAssertEqual(bounded.document["lastDay"] as? String, "2026-11-14")
        }
    }
    /// #170: more than 128 profiles no longer drops every choice; each is
    /// listed and the totals are unchanged.
    func testManyProfilesKeepEveryChoiceAndTheTotals() throws {
        try fixture { ledger, history in
            try add(ledger, count: 129, profiles: true)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            let analytics = try DesktopUsageAnalytics(data: response(history).body)
            XCTAssertNil(analytics.detailNotice)
            XCTAssertEqual(analytics.filterOptions("profile", archivedProfiles: []).count, 130)
            XCTAssertEqual(analytics.present(.init(), now: now).rangeTotal, 129)
        }
    }
#if os(macOS)
    @MainActor func testPeerFactsAreIndependentOfHistoryWriteFailure() throws {
        try fixture { ledger, history in
            try add(ledger)
            let failed = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source],
                write: { _, _ in throw CocoaError(.fileWriteNoPermission) })
            XCTAssertFalse(failed.refresh(now: now))
            let peerURL = history.deletingLastPathComponent().appendingPathComponent(PeerUsageExchange.fileName)
            let peer = PeerUsageRefresh()
            peer.refresh(ledgerPath: ledger.path, fileURL: peerURL, now: now)
            XCTAssertEqual(try PeerUsageExchange.decode(Data(contentsOf: peerURL)).facts.count, 7)
            let stamp = try FileManager.default.attributesOfItem(atPath: peerURL.path)[.modificationDate] as? Date
            peer.refresh(ledgerPath: ledger.path, fileURL: peerURL, now: now.addingTimeInterval(300))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: peerURL.path)[.modificationDate] as? Date, stamp)
        }
    }
    @MainActor func testNativeModelLabelsStaleTotalsAndClearsUnreadableCopy() async throws {
        var paths: (URL, URL)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vzh161-model-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        paths = (root.appendingPathComponent("usage-ledger.db"), root.appendingPathComponent(UsageHistoryDocument.fileName))
        try add(paths.0)
        let lane = UsageHistoryPublication(ledgerURL: paths.0, fileURL: paths.1, sources: [source])
        XCTAssertTrue(lane.refresh(now: now))
        let model = UsageAnalyticsModel(historyURL: paths.1, clock: { self.now })
        await model.refresh()
        XCTAssertEqual(model.presentation?.rangeTotal, 7)
        try add(paths.0, count: 1, suffix: "mutation")
        await model.refresh()
        XCTAssertTrue(model.summary.hasPrefix("Stale")); XCTAssertNotNil(model.notice)
        try Data("broken".utf8).write(to: paths.1)
        await model.refresh()
        XCTAssertNil(model.presentation); XCTAssertTrue(model.summary.contains("unknown"))
    }
    /// #170 review: a publication while a Tool is chosen keeps that Tool's
    /// last chart on screen until its new answer arrives: no "Loading…",
    /// no blank chart, then the new numbers.
    @MainActor func testChosenFilterKeepsItsLastAnswerAcrossAPublication() async throws {
        final class Gate: @unchecked Sendable {
            let lock = NSLock(); var holds = false; let release = DispatchSemaphore(value: 0)
            func pass() { lock.lock(); let wait = holds; lock.unlock(); if wait { release.wait() } }
            func hold(_ value: Bool) { lock.lock(); holds = value; lock.unlock() }
        }
        func waitUntil(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(20)
            while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vzh161-chosen-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("usage-ledger.db"), history = root.appendingPathComponent(UsageHistoryDocument.fileName)
        try add(ledger)
        let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
        XCTAssertTrue(lane.refresh(now: now))
        let gate = Gate()
        defer { gate.hold(false); gate.release.signal() }
        let reader = UsageHistoryFilterReader(ledgerURL: ledger, sources: [source],
                                              settings: { gate.pass(); return Data() }, projectAssignments: [:], projectGroups: [:])
        let model = UsageAnalyticsModel(historyURL: history, filterReader: reader, clock: { self.now })
        await model.refresh()
        XCTAssertEqual(model.presentation?.rangeTotal, 7)
        model.selection.tool = "hermes"
        XCTAssertNil(model.presentation, "a first read has nothing to show yet")
        await waitUntil { model.presentation != nil }
        XCTAssertEqual(model.presentation?.rangeTotal, 7)

        try add(ledger, count: 1, suffix: "new")
        XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(60)))
        gate.hold(true)
        await model.refresh()
        XCTAssertEqual(model.selection.tool, "hermes")
        XCTAssertEqual(model.presentation?.rangeTotal, 7, "the last answer stays while the new one is read")
        XCTAssertFalse(model.summary.contains("Loading"), model.summary)
        XCTAssertNotNil(model.loadingFilter, "the choice is read again for the new history")
        gate.hold(false); gate.release.signal()
        await waitUntil { model.presentation?.rangeTotal == 8 }
        XCTAssertEqual(model.presentation?.rangeTotal, 8, "then the new answer")
        XCTAssertNil(model.filterNotice)
    }
#endif
}
