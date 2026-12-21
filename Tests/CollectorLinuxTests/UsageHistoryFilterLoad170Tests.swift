import XCTest
import Foundation
@testable import ClaudeVisualizerCore

/// #170 review: the filter route's cost. A burst of web reads, each for a
/// different choice, must not take the dashboard listener's request slots or
/// make this Mac's own Analytics wait; a client that hangs up stops its read;
/// HEAD never reads. Also the list bounds a reviewer named: a ledger query at
/// its row limit ("at least N more") and the Profile list's cut, where
/// archived profiles make room.
final class UsageHistoryFilterLoad170Tests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func reader(_ ledger: URL) -> UsageHistoryFilterReader {
        UsageHistoryFilterReader(ledgerURL: ledger, sources: UsageHistoryFilters170Tests.sources, localMachineID: "machine-desk",
                                 settings: { Data() }, projectAssignments: [:], projectGroups: [:])
    }

    /// The large fixture, published, behind a dashboard listener on a
    /// kernel-chosen loopback port. Returns the port, the reader and the
    /// project keys the history lists.
    private func serve(_ body: (UInt16, UsageHistoryFilterReader, [String]) throws -> Void) throws {
        let ledger = folder.appendingPathComponent("usage-ledger.db")
        let history = folder.appendingPathComponent(UsageHistoryDocument.fileName)
        try UsageHistoryFilters170Tests.seed(ledger)
        let publication = UsageHistoryPublication(ledgerURL: ledger, fileURL: history,
                                                  sources: UsageHistoryFilters170Tests.sources, settings: { Data() })
        XCTAssertTrue(publication.refresh(now: Date()))
        let projects = try DesktopUsageAnalytics(data: Data(contentsOf: history))
            .filterOptions("project", archivedProfiles: []).compactMap(\.key)
        XCTAssertGreaterThan(projects.count, 100)
        let reader = reader(ledger)
        let store = AccessKeyStore(directory: folder.appendingPathComponent("keys", isDirectory: true))
        let log = ServerAccessLog(url: folder.appendingPathComponent("access-log/events.json"))
        defer { log.clear() }
        let owner = DispatchQueue(label: "visualizer.linux.filter-load")
        let server = DashboardLocalHTTPServer(port: 0, keyStore: store,
                                              statePath: folder.appendingPathComponent("state.json"),
                                              usagePath: folder.appendingPathComponent("usage-summary.json"),
                                              historyPath: history, historyFilter: reader,
                                              accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
        XCTAssertEqual(owner.sync { server.start() }, .ready)
        defer { owner.sync { server.stop() } }
        try body(try XCTUnwrap(server.boundPort), reader, projects)
    }

    private static func get(_ path: String, port: UInt16) -> (status: Int?, seconds: TimeInterval) {
        let start = Date()
        let reply = DaemonHarness.http("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n",
                                       host: "127.0.0.1", port: port)
        return (reply?.status, Date().timeIntervalSince(start))
    }

    /// The reviewer's flood: sixteen filter requests at once, each for a
    /// different project. Before, they filled every request slot for up to
    /// 20 s each: the history route was refused and the app's own read
    /// waited 20 s for "busy". Now one remote read runs and the others are
    /// told "busy" at once; the history route and the app's read answer
    /// while the flood runs.
    func testFilterFloodLeavesTheListenerAndTheAppsOwnReadFree() throws {
        try serve { port, reader, projects in
            let burst = Array(projects.prefix(16))
            var answers = [(status: Int?, seconds: TimeInterval)](repeating: (nil, 0), count: burst.count)
            let lock = NSLock()
            let flood = DispatchGroup()
            for (index, key) in burst.enumerated() {
                DispatchQueue.global().async(group: flood) {
                    let answer = Self.get("/api/usage-history/filter/project/\(key)", port: port)
                    lock.lock(); answers[index] = answer; lock.unlock()
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
            // While the flood runs: the whole history, and the app's own read
            // of yet another choice.
            let history = Self.get("/api/usage-history", port: port)
            let appStart = Date()
            let appRead = Result { try reader.document(for: .init(project: projects[20])) }
            let appSeconds = Date().timeIntervalSince(appStart)
            XCTAssertEqual(flood.wait(timeout: .now() + 30), .success)

            XCTAssertEqual(history.status, 200, "the history route is never refused by a filter flood")
            XCTAssertLessThan(history.seconds, 2)
            XCTAssertNoThrow(try appRead.get(), "the app's own read never waits behind web readers")
            XCTAssertLessThan(appSeconds, 15)
            let statuses = answers.map(\.status)
            XCTAssertTrue(statuses.allSatisfy { $0 == 200 || $0 == 503 }, "\(statuses)")
            XCTAssertGreaterThanOrEqual(statuses.filter { $0 == 503 }.count, burst.count - 2, "\(statuses)")
            XCTAssertTrue(answers.filter { $0.status == 503 }.allSatisfy { $0.seconds < 2 }, "busy is said at once: \(answers)")
            XCTAssertLessThanOrEqual(reader.buildCount, 3, "at most one remote read and the app's own read ran")
            print("FLOOD_170 history=\(String(format: "%.2f", history.seconds))s app=\(String(format: "%.2f", appSeconds))s "
                  + "ok=\(statuses.filter { $0 == 200 }.count) busy=\(statuses.filter { $0 == 503 }.count) "
                  + "slowest=\(String(format: "%.2f", answers.map(\.seconds).max() ?? 0))s")
        }
    }

    /// HEAD on the filter route never runs a read. A client that hangs up
    /// before its answer is ready stops the read: no ledger read completes
    /// for it, and the next reader is not told "busy".
    func testHeadNeverReadsAndAClientThatHangsUpStopsItsRead() throws {
        try serve { port, reader, projects in
            let head = DaemonHarness.http("HEAD /api/usage-history/filter/project/\(projects[0]) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n",
                                          host: "127.0.0.1", port: port)
            XCTAssertEqual(head?.status, 405)
            XCTAssertEqual(head?.headers["allow"], "GET")
            XCTAssertEqual(reader.buildCount, 0, "HEAD read nothing")
            for key in projects.prefix(3) {
                let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
                var address = sockaddr_in()
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                XCTAssertEqual(connected, 0)
                let request = Array("GET /api/usage-history/filter/project/\(key) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8)
                XCTAssertEqual(send(fd, request, request.count, Int32(MSG_NOSIGNAL)), request.count)
                Glibc.close(fd)
            }
            // Give the server time to notice; a full read here takes seconds.
            Thread.sleep(forTimeInterval: 3)
            XCTAssertEqual(reader.buildCount, 0, "no read finished for a client that had gone")
            XCTAssertEqual(Self.get("/api/usage-history/filter/project/\(projects[5])", port: port).status, 200)
            XCTAssertEqual(reader.buildCount, 1)
        }
    }

    /// A ledger query that hits its 5,000-row bound cannot count what it left
    /// out: the notice says "at least". The Profile list stops at 1,000, and
    /// archived profiles come last, so archiving makes room, as it says.
    func testAtLeastCountAndProfileCutWithArchivedLast() throws {
        let ledger = folder.appendingPathComponent("usage-ledger.db")
        let day = UsageHistoryFilters170Tests.lastDay
        let projectCount = UsageLedgerQueryLimits.maximumLimit + 100
        let profileCount = UsageHistoryDocument.maximumFilterChoices + 10
        do {
            let store = try UsageLedgerStore(path: ledger.path)
            defer { store.close() }
            try store.registerInstallation(installationID: "inst-desk", machineID: "machine-desk", createdAtMs: 0)
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
            var facts = try (0..<projectCount).map { index in
                UsageLedgerFact(installationID: "inst-desk", measurementSource: "f170-claude", sourceEventID: "p\(index)", sourceRevision: 1,
                    harness: UsageHistoryFilters170Tests.anthropicTool,
                    projectID: String(format: "repo-%05d", index), provider: "anthropic", model: "claude-opus-5-5",
                    billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                    counts: .init(totalTokens: Int64(10 + index)), money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1))],
                    sourceAtMs: ms, observedAtMs: ms)
            }
            // Profile `i` has 100 + i tokens: the busiest have the highest numbers.
            facts += try (0..<profileCount).map { index in
                UsageLedgerFact(installationID: "inst-desk", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                    sourceEventID: "h\(index)", sourceRevision: 1, harness: UsageHistoryFilters170Tests.agentTool,
                    profileID: String(format: "prof-%04d", index), childSessionID: "h\(index)", provider: "openai", model: "gpt-5",
                    billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                    counts: .init(totalTokens: Int64(100 + index)), money: [.init(kind: .estimatedAPI, amount: try MicroUSD(1))],
                    sourceAtMs: ms, observedAtMs: ms)
            }
            for chunk in stride(from: 0, to: facts.count, by: 2_000) {
                _ = try store.apply(facts: Array(facts[chunk..<min(chunk + 2_000, facts.count)]), cursor: nil)
            }
        }
        let busiest = (profileCount - 5..<profileCount).map { String(format: "prof-%04d", $0) }
        let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
        defer { store.close() }
        let now = AccountingCalendar.date(fromDayKey: day)!.addingTimeInterval(15 * 3600)
        let built = try UsageHistoryDocument.build(store: store, measurementSources: UsageHistoryFilters170Tests.sources,
                                                   localMachineID: "machine-desk", now: now,
                                                   projectAssignments: [:], projectGroups: [:], archivedProfiles: Set(busiest))
        let analytics = try DesktopUsageAnalytics(data: built.json)
        let notice = try XCTUnwrap(analytics.detailNotice)
        // Projects: the query stopped at its bound, so the count is a floor.
        XCTAssertEqual(analytics.filterOptions("project", archivedProfiles: []).count, UsageHistoryDocument.maximumFilterChoices + 1)
        let omitted = try XCTUnwrap(built.document["filterChoicesOmitted"] as? [String: Int])
        XCTAssertGreaterThan(omitted["project"] ?? 0, 3_000)
        XCTAssertTrue(notice.hasPrefix("The Project and Profile lists show the 1,000 busiest. Not listed: at least "), notice)
        XCTAssertTrue(notice.contains(" projects and 10 profiles; totals include them."), notice)
        XCTAssertFalse(notice.contains("group"), "grouping does not shorten the Project list, so the notice does not suggest it: \(notice)")
        XCTAssertLessThanOrEqual(notice.utf8.count, ReadOnlyPrivacyRules.maximumStringValueBytes)
        // Profiles: 1,010 listed by usage, but the five busiest are archived,
        // so they come last and are the ones cut, with five more.
        XCTAssertEqual(omitted["hermes"], 10)
        let listed = analytics.filterOptions("profile", includeArchived: true, archivedProfiles: []).map(\.label)
        XCTAssertEqual(listed.count, UsageHistoryDocument.maximumFilterChoices + 1)
        for archived in busiest { XCTAssertFalse(listed.contains(archived), archived) }
        XCTAssertTrue(listed.contains(String(format: "prof-%04d", profileCount - 6)), "the busiest live profile is listed")
        XCTAssertFalse(listed.contains("prof-0004"), "the quietest are cut")
        XCTAssertTrue(listed.contains("prof-0005"))
        XCTAssertTrue(notice.hasSuffix("Archived profiles come last, so archiving unused ones in Settings → Usage & reports → Projects makes room."), notice)
        // A listed key always resolves when chosen, whatever its place.
        let quiet = try XCTUnwrap(analytics.filterOptions("profile", archivedProfiles: []).first { $0.label == "prof-0005" }?.key)
        let read = try XCTUnwrap(try UsageHistoryDocument.buildFiltered(
            store: store, measurementSources: UsageHistoryFilters170Tests.sources, localMachineID: "machine-desk", now: now,
            tool: nil, profile: quiet, project: nil, projectAssignments: [:], projectGroups: [:]))
        XCTAssertEqual(try DesktopUsageAnalytics(data: read.json).present(.init(range: .all, metric: .tokens), now: now).rangeTotal, 105)
    }

    // MARK: Review round 2

    /// The large fixture's ledger, unpublished, and its project keys.
    private func seeded() throws -> (URL, [String]) {
        let ledger = folder.appendingPathComponent("usage-ledger.db")
        try UsageHistoryFilters170Tests.seed(ledger)
        let keys = (0..<UsageHistoryFilters170Tests.projects).map {
            ReadOnlyPseudonym.make("project", raw: UsageHistoryFilters170Tests.project($0))
        }
        return (ledger, keys)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Int] = [:]
        private var stopped = false
        func add(_ name: String) { lock.lock(); values[name, default: 0] += 1; lock.unlock() }
        subscript(_ name: String) -> Int { lock.lock(); defer { lock.unlock() }; return values[name] ?? 0 }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    /// One remote client asking for a different choice back to back used to
    /// keep every web reader, this Mac's browser included, on "busy" and one
    /// core busy. This Mac's browser now has its own line, and the remote
    /// address may start only a few reads.
    func testThisMacStaysFreeAndALoopingRemoteReaderIsLimited() throws {
        let (ledger, keys) = try seeded()
        let reader = reader(ledger)
        let counts = Counter()
        let looping = DispatchGroup()
        let start = Date()
        var loopBusySeconds = 0.0, loopSlowest = 0.0
        let duration: TimeInterval = ProcessInfo.processInfo.environment["VISUALIZER_MEASURE_170"] == "1" ? 60 : 15
        DispatchQueue.global().async(group: looping) {
            var index = 0
            while !counts.isStopped {
                let began = Date()
                do {
                    _ = try reader.document(for: .init(project: keys[index % 200]), caller: .remote("192.0.2.10"))
                    counts.add("loop-read")
                    loopBusySeconds += Date().timeIntervalSince(began)
                    loopSlowest = max(loopSlowest, Date().timeIntervalSince(began))
                } catch UsageHistoryFilterReader.Failure.limited(let seconds) {
                    counts.add("loop-limited")
                    XCTAssertGreaterThanOrEqual(seconds, 1)
                    Thread.sleep(forTimeInterval: 0.05)  // a client that asks again at once
                } catch {
                    counts.add("loop-other")
                }
                index += 1
            }
        }
        // A browser on this Mac asks for a different choice once a second.
        var index = 200
        var thisMacSlowest = 0.0
        while Date().timeIntervalSince(start) < duration {
            let began = Date()
            do {
                _ = try reader.document(for: .init(project: keys[index]), caller: .thisMac)
                counts.add("mac-read")
            } catch UsageHistoryFilterReader.Failure.busy { counts.add("mac-busy") } catch { counts.add("mac-other") }
            thisMacSlowest = max(thisMacSlowest, Date().timeIntervalSince(began))
            index += 1
            Thread.sleep(forTimeInterval: max(0, 1 - Date().timeIntervalSince(began)))
        }
        counts.stop()
        XCTAssertEqual(looping.wait(timeout: .now() + 30), .success)
        let elapsed = Date().timeIntervalSince(start)
        print("LOOP_170 elapsed=\(String(format: "%.1f", elapsed))s loop: reads=\(counts["loop-read"]) limited=\(counts["loop-limited"]) "
              + "core=\(String(format: "%.0f", 100 * loopBusySeconds / elapsed))% · this Mac: reads=\(counts["mac-read"]) "
              + "busy=\(counts["mac-busy"]) slowest=\(String(format: "%.2f", thisMacSlowest))s")
        XCTAssertEqual(counts["mac-busy"], 0, "this Mac's browser is never told busy by a remote reader")
        XCTAssertEqual(counts["mac-other"], 0)
        XCTAssertGreaterThan(counts["mac-read"], 3)
        XCTAssertEqual(counts["loop-other"], 0)
        // Six seconds of reading at once, then a fifth of a second per second
        // (one read may overrun what was left).
        XCTAssertLessThanOrEqual(loopBusySeconds, UsageHistoryFilterReader.remoteBudgetSeconds
                                 + UsageHistoryFilterReader.remoteShare * elapsed + loopSlowest + 0.5)
        XCTAssertGreaterThan(counts["loop-limited"], 0)
    }

    /// The per-address allowance: a few reads, then `limited` with the
    /// seconds until the next; other addresses, this Mac and cached answers
    /// are not counted against it, and memory stays bounded.
    func testRemoteAddressAllowanceAndRetryAfter() throws {
        let ledger = folder.appendingPathComponent("usage-ledger.db")
        do {
            let store = try UsageLedgerStore(path: ledger.path)
            defer { store.close() }
            try store.registerInstallation(installationID: "inst-desk", machineID: "machine-desk", createdAtMs: 0)
            let day = UsageHistoryFilters170Tests.lastDay
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
            _ = try store.apply(facts: try (0..<8).map { index in
                UsageLedgerFact(installationID: "inst-desk", measurementSource: "f170-claude", sourceEventID: "e\(index)", sourceRevision: 1,
                    harness: UsageHistoryFilters170Tests.anthropicTool, projectID: "repo-\(index)", provider: "anthropic", model: "claude-opus-5-5",
                    billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                    counts: .init(totalTokens: 10), money: [], sourceAtMs: ms, observedAtMs: ms)
            }, cursor: nil)
        }
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let reader = UsageHistoryFilterReader(ledgerURL: ledger, sources: UsageHistoryFilters170Tests.sources,
                                              settings: { Data() }, projectAssignments: [:], projectGroups: [:],
                                              clock: { clock.now })
        let keys = (0..<8).map { ReadOnlyPseudonym.make("project", raw: "repo-\($0)") }
        let now = AccountingCalendar.date(fromDayKey: UsageHistoryFilters170Tests.lastDay)!.addingTimeInterval(3600)
        func read(_ index: Int, _ caller: UsageHistoryFilterReader.Caller) -> UsageHistoryFilterReader.Failure? {
            do { _ = try reader.document(for: .init(project: keys[index]), now: now, caller: caller); return nil }
            catch { return error as? UsageHistoryFilterReader.Failure ?? .unavailable }
        }
        let remote = UsageHistoryFilterReader.Caller.remote("192.0.2.20")
        // Six seconds of read time; each read here costs the minimum second.
        for index in 0..<6 { XCTAssertNil(read(index, remote), "read \(index)") }
        XCTAssertEqual(read(6, remote), .limited(retryAfter: 1))
        XCTAssertNil(read(5, remote), "a cached answer costs no read")
        XCTAssertNil(read(6, .remote("192.0.2.21")), "another address has its own budget")
        XCTAssertNil(read(7, .thisMac), "this Mac's browser is not limited")
        let fresh = UsageHistoryFilterReader(ledgerURL: ledger, sources: UsageHistoryFilters170Tests.sources,
                                             settings: { Data() }, projectAssignments: [:], projectGroups: [:], clock: { clock.now })
        func readFresh(_ index: Int) -> UsageHistoryFilterReader.Failure? {
            do { _ = try fresh.document(for: .init(project: keys[index]), now: now, caller: remote); return nil }
            catch { return error as? UsageHistoryFilterReader.Failure ?? .unavailable }
        }
        for index in 0..<6 { XCTAssertNil(readFresh(index)) }
        clock.now += 1
        XCTAssertNil(readFresh(6), "a fifth of a second per second comes back")
        XCTAssertEqual(readFresh(7), .limited(retryAfter: 5))
        clock.now += 2
        XCTAssertEqual(readFresh(7), .limited(retryAfter: 3), "Retry-After counts down")
        clock.now += 3
        XCTAssertNil(readFresh(7))
        // Many addresses, each charged for a read: memory stays bounded.
        for address in 0..<200 {
            _ = try? fresh.document(for: .init(project: "project-000000000000"), now: now, caller: .remote("198.51.100.\(address)"))
        }
        XCTAssertLessThanOrEqual(fresh.trackedAddressCount, UsageHistoryFilterReader.trackedAddresses)

        // The route says when to ask again.
        func answer(_ failure: UsageHistoryFilterReader.Failure) -> DashboardLocalHTTP.Response {
            DashboardLocalHTTP.respond(to: Data("GET /api/usage-history/filter/project/\(keys[0]) HTTP/1.1\r\nHost: localhost:8077".utf8),
                peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
                historyFilter: { _ in .failure(failure) })
        }
        let busy = answer(.busy), limited = answer(.limited(retryAfter: 5))
        XCTAssertEqual(busy.status, 503)
        XCTAssertTrue(String(decoding: busy.bytes, as: UTF8.self).contains("\r\nRetry-After: 2\r\n"))
        XCTAssertTrue(String(decoding: busy.body, as: UTF8.self).contains("filter detail busy"))
        XCTAssertEqual(limited.status, 503)
        XCTAssertTrue(String(decoding: limited.bytes, as: UTF8.self).contains("\r\nRetry-After: 5\r\n"))
        XCTAssertTrue(String(decoding: limited.body, as: UTF8.self).contains("filter detail limited"))
    }

    /// A read stops soon after its client hangs up, also while it is still
    /// ranking the choices (the first part of every Profile/Project read).
    func testHangUpStopsTheReadWithinTheRanking() throws {
        let (ledger, keys) = try seeded()
        let reader = reader(ledger)
        let start = Date()
        var stopped: TimeInterval = 0
        XCTAssertThrowsError(try reader.document(for: .init(project: keys[3]), caller: .remote("192.0.2.30"),
                                                 isCancelled: { Date().timeIntervalSince(start) > 0.1 })) {
            XCTAssertEqual($0 as? UsageHistoryFilterReader.Failure, .cancelled)
            stopped = Date().timeIntervalSince(start)
        }
        print("HANGUP_170 stopped \(String(format: "%.2f", stopped - 0.1))s after the hang-up")
        XCTAssertLessThan(stopped, 0.9)
        XCTAssertEqual(reader.buildCount, 0)
    }
}
