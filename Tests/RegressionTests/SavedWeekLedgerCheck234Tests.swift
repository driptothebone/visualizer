import Foundation
import ClaudeVisualizerCore

// Issue #234: `visualizer history` showed the Claude row with 0 tokens for
// weeks whose Claude Code usage the usage ledger holds. Each saved week is
// checked once against the ledger. The Core rule `SavedWeekLedgerCheck` is
// tested in Tests/HermesIncrementalReadTests/SavedWeekLedgerCheck234Tests.swift.
// This file checks the app wiring.

private func savedWeek234Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: saved week and the ledger (#234): \(message)\n", stderr)
        exit(1)
    }
}

private func testTheAppChecksSavedWeeksAgainstTheLedger() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func read(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/" + path),
                         encoding: .utf8)) ?? ""
    }
    let service = read("Services/CLILedgerIngestionService.swift")
    let router = read("Services/AppControlRouter.swift")
    let snapshot = read("Models/WeeklySnapshot.swift")
    savedWeek234Expect(!service.isEmpty && !router.isEmpty && !snapshot.isEmpty,
                       "the ledger service, the control router and the weekly model are readable")

    // The check runs on the ledger's own actor, on the Claude Code weeks,
    // and only in a round that has read every transcript: a week checked
    // against a ledger that is still catching up would take a partial total.
    savedWeek234Expect(service.contains("SavedWeekLedgerCheck.checkClaudeWeeks(")
                        && service.contains("directory: archiveRoot.appendingPathComponent(\"weekly-reports\", isDirectory: true),")
                        && service.contains("settled: &settledSavedWeeks"),
                       "the ledger service checks the saved Claude Code weeks")
    if let caughtUp = service.range(of: "if !outcome.hasBacklog, !outcome.cancelled, !Task.isCancelled {"),
       let check = service.range(of: "SavedWeekLedgerCheck.checkClaudeWeeks("),
       let read = service.range(of: "let outcome = importer.runRound(store: store, nowMs: nowMs)") {
        savedWeek234Expect(read.lowerBound < caughtUp.lowerBound && caughtUp.lowerBound < check.lowerBound,
                           "the check runs after the round's transcript read, only when nothing is left to read")
    } else {
        savedWeek234Expect(false, "the check is behind the caught-up condition")
    }

    // The saved file's key is the one the app model reads, and `history`
    // applies it: an unknown week has no numbers.
    savedWeek234Expect(snapshot.contains("var \(SavedWeekLedgerCheck.key): String? = nil"),
                       "the weekly model reads the key the check writes")
    savedWeek234Expect(router.contains(".applying(ledgerCheck: snapshot.ledgerCheck)"),
                       "`history` shows a checked week by its check")
}

func runSavedWeekLedgerCheck234Tests() {
    testTheAppChecksSavedWeeksAgainstTheLedger()
    print("Saved week and the ledger (#234) checks passed")
}
