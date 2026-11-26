import XCTest
@testable import ClaudeVisualizerCore

/// #150: history and peer usage publication follow the exact #177 C2 content
/// revision, not the ledger file stamp. A write that changes no content must
/// build and encode nothing; a changed fact, hour, day, setting, explicit
/// request, missing file or missing revision must still rebuild.
final class UsageHistory150GateTests: XCTestCase {
    private let now = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(12 * 3600 + 60)
    private let source = HermesLedgerMeasurementSource.sessionModelUsage
    private func fixture(_ body: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz150-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("usage-ledger.db"), root.appendingPathComponent(UsageHistoryDocument.fileName))
    }
    private func facts(count: Int, suffix: String, tokens: Int64 = 100) throws -> [UsageLedgerFact] {
        try (0..<count).map { i in
            let day = AccountingCalendar.dayKey("2026-11-14", shiftedByDays: -(i % 5))!
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
            return UsageLedgerFact(installationID: "local", measurementSource: source, sourceEventID: "\(suffix)-\(i)", sourceRevision: 0,
                harness: UsageHarness(rawValue: "hermes")!, profileID: "profile-\(i % 3)", projectID: "project-\(i % 2)", childSessionID: "\(suffix)-\(i)",
                provider: "fixture", model: "fixture", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: day, counts: .init(totalTokens: tokens),
                money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1_000_000))], sourceAtMs: ms, observedAtMs: ms)
        }
    }
    private func add(_ ledger: URL, count: Int = 12, suffix: String = "a", tokens: Int64 = 100) throws {
        let store = try UsageLedgerStore(path: ledger.path)
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "fixture", createdAtMs: 0)
        _ = try store.apply(facts: try facts(count: count, suffix: suffix, tokens: tokens))
        store.close()
        try settle(ledger, facts: try facts(count: count, suffix: suffix, tokens: tokens))
    }
    private func revision(_ ledger: URL) throws -> String? {
        let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
        defer { store.close() }
        return try store.publicationContentRevision()
    }
    /// A writer finishes its bounded derived-state maintenance over its next
    /// rounds (seen here: two more applies of the same facts), and that
    /// maintenance is content to the revision. The gate is about the settled
    /// ledger after it.
    private func settle(_ ledger: URL, facts: [UsageLedgerFact]) throws {
        var last = try revision(ledger)
        for _ in 0..<50 {
            let store = try UsageLedgerStore(path: ledger.path)
            _ = try store.apply(facts: facts)
            store.close()
            let next = try revision(ledger)
            if next == last, next != nil { return }
            last = next
        }
        XCTFail("the fixture ledger did not settle")
    }
    /// What an ingestion round with nothing new does: the same facts again and
    /// a bookkeeping stamp. The file changes; no content does.
    private func touchWithoutContentChange(_ ledger: URL, round: Int) throws {
        let before = try UsageHistoryPublication.ledgerStamp(ledger)
        let store = try UsageLedgerStore(path: ledger.path)
        _ = try store.apply(facts: try facts(count: 12, suffix: "a"))
        try store.withStatement("INSERT OR REPLACE INTO ledger_metadata (key, value) VALUES (?, ?);") { statement in
            try store.bind(statement, 1, "session_attribution_stamp.fixture")
            try store.bind(statement, 2, "round-\(round)")
            try store.stepToCompletion(statement)
        }
        store.close()
        XCTAssertNotEqual(try UsageHistoryPublication.ledgerStamp(ledger), before, "the ledger file itself did change")
    }
    private func freshBuild(_ ledger: URL, at: Date) throws -> Data {
        let other = ledger.deletingLastPathComponent().appendingPathComponent("oracle-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: other); try? FileManager.default.removeItem(at: UsageHistoryPublication.statusURL(other)) }
        let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: other, sources: [source])
        XCTAssertTrue(lane.refresh(now: at))
        return try Data(contentsOf: other)
    }

    /// Records real repository identities in the process-wide resolver, then
    /// deletes the folders (the app's resolver outlives worktrees).
    private func recordDeletedRepositories(_ names: [String]) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz150-repos-\(UUID())")
        for name in names {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
            XCTAssertEqual(UsageProjectResolver.shared.projectID(forWorkingDirectory: folder.path), name)
        }
        try FileManager.default.removeItem(at: root)
    }
    /// Replaces the file the way another process would: a new file renamed
    /// over the path (so a new inode), never an in-place write.
    private func replace(_ url: URL, with bytes: Data) throws {
        let staged = url.appendingPathExtension("staged-\(UUID())")
        try bytes.write(to: staged)
        XCTAssertEqual(rename(staged.path, url.path), 0)
    }

    // MARK: Recorded repositories (Mac verification)

    /// The app's `UsageProjectResolver.shared` holds recorded repositories
    /// (the Mini has many deleted worktrees). Opening a ledger restored their
    /// keys with the `git_resolution.` prefix cut off twice, so the restored
    /// keys never equalled the resolver's, `reconcileProjectNames` rewrote
    /// every row on each apply, and the content revision never settled.
    func testRevisionSettlesWithRecordedRepositoriesOfDeletedFolders() throws {
        try recordDeletedRepositories(["repo-a-\(UUID().uuidString.prefix(4))", "repo-b-\(UUID().uuidString.prefix(4))"])
        let recorded = UsageProjectResolver.shared.recordedRepositories
        XCTAssertGreaterThanOrEqual(recorded.count, 2)
        try fixture { ledger, history in
            try add(ledger)   // fails with "did not settle" when the revision keeps moving
            let before = try revision(ledger)
            for _ in 0..<5 {
                let store = try UsageLedgerStore(path: ledger.path)
                _ = try store.apply(facts: try facts(count: 12, suffix: "a"))
                store.close()
            }
            XCTAssertEqual(try revision(ledger), before, "reopening and applying the same facts changes no content")
            // The ledger holds exactly the resolver's keys, unmangled, and
            // opening it adds nothing to the resolver.
            let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
            defer { store.close() }
            let stored = try store.metadataValues(withPrefix: "git_resolution.", limit: UsageLedgerStore.projectMetadataRestoreLimit)
            XCTAssertEqual(Set(stored.map { $0.0 }), Set(UsageProjectResolver.shared.recordedRepositories.keys))
            XCTAssertTrue(stored.allSatisfy { $0.0.hasPrefix("git-path-") })
            XCTAssertEqual(UsageProjectResolver.shared.recordedRepositories, UsageProjectResolver.shared.recordedRepositories.filter { $0.key.hasPrefix("git-path-") })
            for (key, identity) in recorded { XCTAssertEqual(UsageProjectResolver.shared.recordedRepositories[key], identity) }
            // And the gate engages: no content change, no rebuild.
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            try touchWithoutContentChange(ledger, round: 1)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(120)))
            XCTAssertEqual(lane.buildCount, 1)
        }
    }
    /// Rows the double-strip wrote (keys without the path-key dimension) are
    /// inert: not restored into the resolver, and not a reason to rewrite.
    func testLedgerRowsMangledByTheOldRestoreAreIgnored() throws {
        try recordDeletedRepositories(["repo-c-\(UUID().uuidString.prefix(4))"])
        try fixture { ledger, _ in
            try add(ledger)
            let identity = try XCTUnwrap(UsageProjectResolver.shared.recordedRepositories.values.first)
            let value = String(decoding: try JSONEncoder().encode(identity), as: UTF8.self)
            let known = Set(UsageProjectResolver.shared.recordedRepositories.keys)
            let store = try UsageLedgerStore(path: ledger.path)
            for mangled in ["", "c55214", "ef93531373cf"] { try store.writeMetadata(key: "git_resolution." + mangled, value: value) }
            store.close()
            try settle(ledger, facts: try facts(count: 12, suffix: "a"))
            XCTAssertEqual(Set(UsageProjectResolver.shared.recordedRepositories.keys), known, "mangled rows are not restored")
        }
    }

    // MARK: Peer output file

    func testPeerReplacedOutputFileIsVerifiedAndRepaired() throws {
        try fixture { ledger, history in
            try add(ledger)
            let file = history.deletingLastPathComponent().appendingPathComponent(PeerUsageExchange.fileName)
            let peer = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes())
            XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            let good = try Data(contentsOf: file)

            // Corrupt replacement, then a bookkeeping-only ledger write.
            try replace(file, with: Data("corrupt".utf8))
            try touchWithoutContentChange(ledger, round: 1)
            XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            XCTAssertEqual(try Data(contentsOf: file), good, "a corrupt replacement is repaired")
            XCTAssertEqual(peer.encodeCount, 2)

            // Same size, in place, without a rename: the change time still differs.
            var inPlace = good; inPlace[inPlace.startIndex] ^= 0x01
            let handle = try FileHandle(forWritingTo: file); try handle.write(contentsOf: inPlace); try handle.close()
            try touchWithoutContentChange(ledger, round: 2)
            XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            XCTAssertEqual(try Data(contentsOf: file), good, "an in-place overwrite is repaired")

            // Control: an untouched output file costs nothing.
            let encodes = peer.encodeCount
            for round in 4...8 {
                try touchWithoutContentChange(ledger, round: round)
                XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            }
            XCTAssertEqual(peer.encodeCount, encodes, "unchanged output: zero encodes")
            XCTAssertEqual(try Data(contentsOf: file), good)
        }
    }
    func testPeerValidButObsoleteReplacementIsRepaired() throws {
        try fixture { ledger, history in
            try add(ledger)
            let file = history.deletingLastPathComponent().appendingPathComponent(PeerUsageExchange.fileName)
            let peer = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes())
            XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            let obsolete = try Data(contentsOf: file)

            let store = try UsageLedgerStore(path: ledger.path)
            var changed = try facts(count: 2, suffix: "a")
            changed[0] = try facts(count: 1, suffix: "a", tokens: 150)[0].revised(1)
            _ = try store.apply(facts: changed)
            store.close()
            try settle(ledger, facts: changed)
            XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            let current = try Data(contentsOf: file)
            XCTAssertNotEqual(current, obsolete)

            try replace(file, with: obsolete)   // decodes, but is not the current document
            XCTAssertNoThrow(try PeerUsageExchange.decode(obsolete))
            let before = peer.encodeCount
            try touchWithoutContentChange2(ledger, changed: changed)
            XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            XCTAssertEqual(peer.encodeCount, before + 1)
            XCTAssertEqual(try Data(contentsOf: file), current, "the obsolete document is replaced by the current one")
        }
    }

    // MARK: Peer refresh adapter (settings and name sharing reach the key)

    func testPeerRefreshAdapterFollowsSettingsAndNameSharingWithoutLedgerWrites() throws {
        try fixture { ledger, history in
            try add(ledger)
            let file = history.deletingLastPathComponent().appendingPathComponent(PeerUsageExchange.fileName)
            var settings = Data("price-1".utf8), names = true
            let publication = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes(), settings: { settings })
            let refresh = PeerUsageRefresh(publication: publication, machineName: { "fixture" }, shareNames: { names })
            func oracle(shareNames: Bool) throws -> Data {
                let other = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes(), settings: { settings })
                let url = file.appendingPathExtension("oracle-\(UUID())")
                XCTAssertNil(other.publish(ledgerPath: ledger.path, fileURL: url, machineName: "fixture", shareNames: shareNames))
                defer { try? FileManager.default.removeItem(at: url) }
                return try Data(contentsOf: url)
            }
            refresh.refresh(ledgerPath: ledger.path, fileURL: file, now: now)
            XCTAssertEqual(publication.encodeCount, 1)
            let withNames = try Data(contentsOf: file)
            XCTAssertEqual(withNames, try oracle(shareNames: true))

            // Inside the cadence nothing runs at all.
            names = false
            refresh.refresh(ledgerPath: ledger.path, fileURL: file, now: now.addingTimeInterval(30))
            XCTAssertEqual(publication.encodeCount, 1)
            // The ledger file is untouched; only the name choice moved.
            refresh.refresh(ledgerPath: ledger.path, fileURL: file, now: now.addingTimeInterval(120))
            XCTAssertEqual(publication.encodeCount, 2, "the name choice reaches the exact key")
            let withoutNames = try Data(contentsOf: file)
            XCTAssertNotEqual(withoutNames, withNames, "the names are removed")
            XCTAssertEqual(withoutNames, try oracle(shareNames: false))

            settings = Data("price-2".utf8)
            refresh.refresh(ledgerPath: ledger.path, fileURL: file, now: now.addingTimeInterval(240))
            XCTAssertEqual(publication.encodeCount, 3, "a settings change reaches the exact key")

            // Control: nothing changed, the adapter encodes nothing.
            for round in 1...5 {
                refresh.refresh(ledgerPath: ledger.path, fileURL: file, now: now.addingTimeInterval(240 + Double(round) * 120))
            }
            XCTAssertEqual(publication.encodeCount, 3)
            XCTAssertEqual(publication.skipCount, 5)
        }
    }

    // MARK: History

    func testFileChangesWithoutContentChangeBuildNothing() throws {
        try fixture { ledger, history in
            try add(ledger)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            XCTAssertEqual(lane.buildCount, 1)
            for round in 1...10 {
                try touchWithoutContentChange(ledger, round: round)
                let at = now.addingTimeInterval(Double(round) * 120)
                XCTAssertTrue(lane.refresh(now: at), "the document keeps following the ledger file")
                XCTAssertEqual(lane.buildCount, 1, "round \(round): unchanged content is not rebuilt")
                let data = try Data(contentsOf: history)
                XCTAssertNoThrow(try UsageHistoryPublication.validated(data, ledgerURL: ledger, historyURL: history, now: at.addingTimeInterval(600)),
                                 "readers still see a current document")
                XCTAssertEqual(data, try freshBuild(ledger, at: at), "round \(round): the bytes equal a full rebuild")
            }
            XCTAssertEqual(lane.writeCount, 11)
        }
    }
    func testChangedFactRebuildsExactlyOnce() throws {
        try fixture { ledger, history in
            try add(ledger)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            try touchWithoutContentChange(ledger, round: 1)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(120)))
            XCTAssertEqual(lane.buildCount, 1)
            // Same number of facts and the same total: one fact gains what another loses.
            let store = try UsageLedgerStore(path: ledger.path)
            var changed = try facts(count: 2, suffix: "a")
            changed[0] = try facts(count: 1, suffix: "a", tokens: 150)[0].revised(1)
            changed[1] = try facts(count: 2, suffix: "a", tokens: 50)[1].revised(1)
            _ = try store.apply(facts: changed)
            store.close()
            try settle(ledger, facts: changed)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(240)))
            XCTAssertEqual(lane.buildCount, 2, "an equal-count, equal-sum change is still a change")
            XCTAssertEqual(try Data(contentsOf: history), try freshBuild(ledger, at: now.addingTimeInterval(240)))
            try touchWithoutContentChange2(ledger, changed: changed)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(360)))
            XCTAssertEqual(lane.buildCount, 2)
        }
    }
    private func touchWithoutContentChange2(_ ledger: URL, changed: [UsageLedgerFact]) throws {
        let store = try UsageLedgerStore(path: ledger.path)
        _ = try store.apply(facts: changed)
        try store.withStatement("INSERT OR REPLACE INTO ledger_metadata (key, value) VALUES (?, ?);") { statement in
            try store.bind(statement, 1, "session_attribution_stamp.fixture")
            try store.bind(statement, 2, "again-\(UUID())")
            try store.stepToCompletion(statement)
        }
        store.close()
    }
    func testHourAndDayRolloverRebuild() throws {
        try fixture { ledger, history in
            try add(ledger)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source])
            XCTAssertTrue(lane.refresh(now: now))
            try touchWithoutContentChange(ledger, round: 1)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(1800)))
            XCTAssertEqual(lane.buildCount, 1, "same accounting hour")
            // Quiet machine: the ledger file is NOT touched, only the clock moves.
            let hourLater = now.addingTimeInterval(3600)
            XCTAssertTrue(lane.refresh(now: hourLater), "the next accounting hour is published without any ledger write")
            XCTAssertEqual(lane.buildCount, 2, "a new accounting hour rebuilds")
            XCTAssertEqual(try Data(contentsOf: history), try freshBuild(ledger, at: hourLater), "the bytes equal a same-time full build")
            XCTAssertFalse(lane.refresh(now: hourLater.addingTimeInterval(600)), "the same hour settles again")
            XCTAssertEqual(lane.buildCount, 2)
            // A new day rebuilds even when the ledger file was not touched.
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(86_400)))
            XCTAssertEqual(lane.buildCount, 3, "a new accounting day rebuilds")
        }
    }
    func testSettingsRequestMissingFileAndMissingRevisionRebuild() throws {
        try fixture { ledger, history in
            try add(ledger)
            var settings = Data("one".utf8)
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: [source], settings: { settings })
            XCTAssertTrue(lane.refresh(now: now))
            try touchWithoutContentChange(ledger, round: 1)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(120)))
            XCTAssertEqual(lane.buildCount, 1)

            // Settings only: the ledger file is not touched and the hour is the same.
            settings = Data("two".utf8)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(240)), "a settings change is published without any ledger write")
            XCTAssertEqual(lane.buildCount, 2, "changed settings bytes rebuild")
            XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(300)), "and settle again")
            XCTAssertEqual(lane.buildCount, 2)

            lane.invalidate()
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(250)))
            XCTAssertEqual(lane.buildCount, 3, "an explicit request rebuilds")

            try FileManager.default.removeItem(at: history)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(400)))
            XCTAssertEqual(lane.buildCount, 4, "a missing document is rebuilt")

            // No verifiable revision: every publication rebuilds, as before.
            try touchWithoutContentChange(ledger, round: 3)
            try FileManager.default.removeItem(atPath: UsageLedgerCompanion.url(for: ledger).path)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(520)))
            XCTAssertEqual(lane.buildCount, 5, "a ledger without its revision is rebuilt")
        }
    }

    // MARK: Peer usage

    func testPeerFileChangesWithoutContentChangeEncodeNothing() throws {
        try fixture { ledger, history in
            try add(ledger)
            let file = history.deletingLastPathComponent().appendingPathComponent(PeerUsageExchange.fileName)
            let peer = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes())
            XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            XCTAssertEqual(peer.encodeCount, 1)
            let bytes = try Data(contentsOf: file)
            for round in 1...10 {
                try touchWithoutContentChange(ledger, round: round)
                XCTAssertNil(peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: "fixture", shareNames: false))
            }
            XCTAssertEqual(peer.encodeCount, 1, "unchanged content is not read or encoded")
            XCTAssertEqual(peer.skipCount, 10)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            let oracle = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes())
            let other = file.appendingPathExtension("oracle")
            XCTAssertNil(oracle.publish(ledgerPath: ledger.path, fileURL: other, machineName: "fixture", shareNames: false))
            XCTAssertEqual(try Data(contentsOf: other), bytes, "the skipped file equals a full publication")
        }
    }
    func testPeerChangedFactSettingsNamesAndMissingFileEncode() throws {
        try fixture { ledger, history in
            try add(ledger)
            let file = history.deletingLastPathComponent().appendingPathComponent(PeerUsageExchange.fileName)
            var settings = Data("one".utf8)
            let peer = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes(), settings: { settings })
            func publish(shareNames: Bool = false, name: String = "fixture") -> String? {
                peer.publish(ledgerPath: ledger.path, fileURL: file, machineName: name, shareNames: shareNames)
            }
            XCTAssertNil(publish()); XCTAssertNil(publish())
            XCTAssertEqual(peer.encodeCount, 1)

            let store = try UsageLedgerStore(path: ledger.path)
            var changed = try facts(count: 2, suffix: "a")
            changed[0] = try facts(count: 1, suffix: "a", tokens: 150)[0].revised(1)
            changed[1] = try facts(count: 2, suffix: "a", tokens: 50)[1].revised(1)
            _ = try store.apply(facts: changed)
            store.close()
            try settle(ledger, facts: changed)
            XCTAssertNil(publish())
            XCTAssertEqual(peer.encodeCount, 2, "an equal-count, equal-sum change is encoded")
            XCTAssertEqual(try PeerUsageExchange.decode(Data(contentsOf: file)).facts.first { $0.counts.totalTokens == 150 }?.sourceRevision, 1)

            settings = Data("two".utf8)
            XCTAssertNil(publish()); XCTAssertEqual(peer.encodeCount, 3, "changed settings bytes encode")
            XCTAssertNil(publish(shareNames: true)); XCTAssertEqual(peer.encodeCount, 4, "the name sharing choice encodes")
            XCTAssertNil(publish(shareNames: true, name: "renamed")); XCTAssertEqual(peer.encodeCount, 5, "a machine name change encodes")
            try FileManager.default.removeItem(at: file)
            XCTAssertNil(publish(shareNames: true, name: "renamed")); XCTAssertEqual(peer.encodeCount, 6, "a missing file is published")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

            try FileManager.default.removeItem(atPath: UsageLedgerCompanion.url(for: ledger).path)
            XCTAssertNil(publish(shareNames: true, name: "renamed")); XCTAssertNil(publish(shareNames: true, name: "renamed"))
            XCTAssertEqual(peer.encodeCount, 8, "a ledger without its revision is always encoded")
        }
    }
    func testPseudonymHexIsUnchanged() {
        let bytes: [UInt8] = [0x00, 0x01, 0x0f, 0x10, 0x7f, 0x80, 0xab, 0xff]
        XCTAssertEqual(PeerUsageExchange.lowercaseHex(bytes), bytes.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(PeerUsageExchange.pseudonym("event", "fixture"),
                       "pu2-" + CLILedgerText.sha256Hex("visualizer-peer-v2|event|fixture"))
    }
}

private extension UsageLedgerFact {
    func revised(_ revision: Int64) -> UsageLedgerFact {
        UsageLedgerFact(installationID: installationID, measurementSource: measurementSource, sourceEventID: sourceEventID, sourceRevision: revision,
            harness: harness, profileID: profileID, projectID: projectID, childSessionID: childSessionID,
            provider: provider, model: model, billingClass: billingClass, quality: quality,
            periodGrain: periodGrain, dayKey: dayKey, counts: counts, money: money, sourceAtMs: sourceAtMs, observedAtMs: observedAtMs)
    }
}
