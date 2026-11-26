import XCTest
@testable import ClaudeVisualizerCore

extension SettledRound4Tests {
    func testFreshnessGraceAndFailureBackoff() throws {
        try fixture { store, ledger, history in
            let now = Date(timeIntervalSince1970: 1794312000)
            let lane = UsageHistoryPublication(ledgerURL: ledger,fileURL: history)
            XCTAssertTrue(lane.refresh(now: now))
            let data = try Data(contentsOf: history)
            _ = try store.apply(facts: [self.fact(0,1)], cursors: [])
            for age in [0.0,60,90] {
                XCTAssertNoThrow(try UsageHistoryPublication.validated(data,ledgerURL: ledger,historyURL: history,now: now.addingTimeInterval(age)))
            }
            XCTAssertThrowsError(try UsageHistoryPublication.validated(data,ledgerURL: ledger,historyURL: history,now: now.addingTimeInterval(91)))
            var attempts = 0
            let failing = UsageHistoryPublication(ledgerURL: ledger,fileURL: history,write: { data,url in
                attempts += 1
                if attempts < 3 { throw CocoaError(.fileWriteNoPermission) }
                try SecureAtomicFileWriter.write(data,to: url)
            })
            XCTAssertFalse(failing.refresh(now: now))
            XCTAssertThrowsError(try UsageHistoryPublication.validated(data,ledgerURL: ledger,historyURL: history,now: now))
            XCTAssertFalse(failing.refresh(now: now.addingTimeInterval(4)))
            XCTAssertEqual(attempts,1)
            XCTAssertFalse(failing.refresh(now: now.addingTimeInterval(5)))
            XCTAssertFalse(failing.refresh(now: now.addingTimeInterval(14)))
            XCTAssertEqual(attempts,2)
            XCTAssertTrue(failing.refresh(now: now.addingTimeInterval(15)))
            XCTAssertNil(failing.lastFailure)
            XCTAssertNoThrow(try UsageHistoryPublication.validated(Data(contentsOf: history),ledgerURL: ledger,historyURL: history,now: now.addingTimeInterval(15)))
        }
    }
    func testConsistencyCorrectsMismatchAndRunsOnlyAtSlowCadence() throws {
        try fixture { store,_,_ in
            _ = try store.apply(facts:[self.fact(0,1)])
            try store.execute("UPDATE weekly_running SET tokens=99999")
            let before = SettledWork.shared.count(.weeklyFullRecomputes)
            try store.checkWeeklyConsistency(force:true)
            XCTAssertEqual(SettledWork.shared.count(.weeklyFullRecomputes)-before,1)
            let cache = LedgerWeeklyTotalsCache()
            XCTAssertEqual(try cache.read(store:store,weekKey:"2026-W46")[.hermes]?.tokens,1001)
            let work = SettledWork.shared.snapshot()
            for _ in 0..<30 { try store.checkWeeklyConsistency() }
            XCTAssertTrue(SettledWork.shared.since(work).isEmpty)
        }
    }
    func testRollbackAndReopenDoNotLoseOrDoubleCountMaterialization() throws {
        try fixture { store,ledger,_ in
            _ = try store.apply(facts:[self.fact(0,1),self.fact(1,1)])
            enum Failure: Error { case injected }
            XCTAssertThrowsError(try store.batched {
                _ = try store.apply(facts:[self.fact(0,2)])
                try store.clearUsageHistory()
                throw Failure.injected
            })
            let reopened = try UsageLedgerStore(path:ledger.path)
            defer { reopened.close() }
            XCTAssertEqual(try LedgerWeeklyTotalsCache().read(store:reopened,weekKey:"2026-W46"),try LedgerWeeklyTotals.read(store:store,weekKey:"2026-W46"))
        }
    }
    func testUnknownPriceIsNotAnExactZeroAndRateResolutionIsCached() throws {
        try fixture { store,_,_ in
            var fact = self.fact(0,1)
            fact.provider = "unknown"; fact.model = "unverified-model"; fact.billingClass = .unknown
            _ = try store.apply(facts:[fact])
            let values = try LedgerWeeklyTotalsCache().read(store:store,weekKey:"2026-W46")
            XCTAssertNil(values[.hermes]?.knownCostUSD)
            XCTAssertEqual(values[.hermes]?.unpricedFacts,1)
            let before = SettledWork.shared.count(.pricingResolutions)
            for _ in 0..<30 { _ = PricingProvenance.currentEntry(provider:"synthetic-missing-route-r4",model:"fixture") }
            XCTAssertEqual(SettledWork.shared.count(.pricingResolutions)-before,1,"negative rate lookups are bounded too")
        }
    }
    // Runs on Linux too since #168 (pinned-directory SQLite snapshots).
    func testBackupImportSettlesDeltasBeforeCommitAndExplicitRequestBypassesCadence() throws {
        try fixture { store,ledger,history in
            let root = ledger.deletingLastPathComponent()
            let backup = root.deletingLastPathComponent().appendingPathComponent("vzr4-\(UUID()).visualizerbackup")
            defer { try? FileManager.default.removeItem(at:backup) }
            _ = try store.apply(facts:[self.fact(0,1)])
            try UsageLedgerBackup.download(from:root,to:backup,machineLabel:"fixture")
            try store.clearUsageHistory()
            XCTAssertEqual(try UsageLedgerBackup.importBackup(backup,into:root),1)
            let reader = try UsageLedgerStore.openReadOnly(path:ledger.path)
            defer { reader.close() }
            XCTAssertEqual(try LedgerWeeklyTotalsCache().read(store:reader,weekKey:"2026-W46")[.hermes]?.tokens,1001)
            XCTAssertEqual(try UsageLedgerBackup.importBackup(backup,into:root),0)
            XCTAssertEqual(try LedgerWeeklyTotalsCache().read(store:reader,weekKey:"2026-W46")[.hermes]?.tokens,1001)
            let now = Date()
            let lane = UsageHistoryPublication(ledgerURL:ledger,fileURL:history)
            XCTAssertTrue(lane.refresh(now:now))
            try UsageHistoryPublication.requestImmediate(fileURL:history)
            XCTAssertTrue(lane.refresh(now:now.addingTimeInterval(1)))
        }
    }
    func testRawFactAndMoneyUPSERTImportsMaintainTheSameValue() throws {
        try fixture { store,_,_ in
            _ = try store.apply(facts:[self.fact(0,1)])
            let columns = try store.withStatement("PRAGMA table_info(usage_fact)") { s -> [String] in
                var names: [String] = []
                while try store.stepRow(s) { if let name = store.columnText(s,1), name != "fact_id" { names.append(name) } }
                return names
            }.joined(separator:",")
            for _ in 0..<5 {
                try store.batched {
                    try store.execute("INSERT INTO usage_fact(\(columns)) SELECT \(columns) FROM usage_fact WHERE source_event_id='event-0' ON CONFLICT(installation_id,measurement_source,source_event_id,period_grain) DO UPDATE SET total_tokens=excluded.total_tokens+1,source_revision=excluded.source_revision+1")
                    try store.execute("INSERT INTO usage_money SELECT fact_id,'actualAPI',123456 FROM usage_fact WHERE source_event_id='event-0' ON CONFLICT(fact_id,kind) DO UPDATE SET amount_micro_usd=excluded.amount_micro_usd")
                }
            }
            let values = try LedgerWeeklyTotalsCache().read(store:store,weekKey:"2026-W46")
            XCTAssertEqual(values,try LedgerWeeklyTotals.read(store:store,weekKey:"2026-W46"))
            XCTAssertEqual(values[.hermes]?.tokens,1006)
            XCTAssertEqual(values[.hermes]?.knownCostUSD,0.123456)
        }
    }
    func testPublisherPollsBetweenSlowerWriterRoundsDoNotPublishEarly() throws {
        for writerPeriod in [10,15,30] {
            try fixture { store,ledger,history in
                let start = Date(timeIntervalSince1970:1794312000)
                let lane = UsageHistoryPublication(ledgerURL:ledger,fileURL:history)
                XCTAssertTrue(lane.refresh(now:start))
                let initial = lane.writeCount
                var revision = 0
                for elapsed in stride(from:5,through:180,by:5) {
                    if elapsed % writerPeriod == 0 {
                        revision += 1
                        _ = try store.apply(facts:[self.fact(0,revision)])
                    }
                    _ = lane.refresh(now:start.addingTimeInterval(Double(elapsed)))
                }
                XCTAssertLessThanOrEqual(lane.writeCount-initial,3,"writer period \(writerPeriod), independent 5-second publisher polls")
            }
        }
    }
    func testNoFullAggregatesWhileFactsChange() throws {
        try fixture { store,_,_ in
            let work = SettledWork.shared.snapshot()
            let cache = LedgerWeeklyTotalsCache()
            for round in 1...30 {
                _ = try store.apply(facts:[self.fact(0,round)])
                _ = try cache.read(store:store,weekKey:"2026-W46")
            }
            XCTAssertEqual(SettledWork.shared.count(.weeklyAggregateReads),work[.weeklyAggregateReads] ?? 0)
            XCTAssertEqual(SettledWork.shared.count(.weeklyFullRecomputes),work[.weeklyFullRecomputes] ?? 0)
            XCTAssertEqual(SettledWork.shared.since(work)[.weeklyDeltaFacts],30)
        }
    }
}
