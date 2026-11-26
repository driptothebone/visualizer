import Foundation

// s128 — the regression runner deletes what it leaves in the temp folder.
//
// Every fixture helper writes a uniquely named file or folder under
// `FileManager.default.temporaryDirectory` (`<name>-<UUID>…`) and none of them
// deleted it: 368 local runs had left 28,500 entries (test ledgers, SQLite
// fixtures, JSONL transcripts) filling the owner's disk. Rather than touch a
// hundred helpers, the runner sweeps at both ends:
//
//   - at the start, leftovers older than `staleAfter` (a run that failed and
//     exited early, or a build from before this sweep);
//   - at the end of a passing run, everything this run created.
//
// Only this suite's own name families, carrying a UUID, are ever removed —
// never another tool's temp files (Codex, pytest, SwiftPM locks).
enum RegressionTempSweep {
    private static let familyPattern = try! NSRegularExpression(
        pattern: "^(opencode|claude-|codex|fixture|stop-hook|s1[0-9]{2}|visualizer-|plan[0-9]+)"
            + "[A-Za-z0-9_.-]*?-?[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
    )
    /// Long enough that a concurrently running suite (the fresh-clone gate
    /// runs one in its clone) never loses a fixture it is still reading.
    static let staleAfter: TimeInterval = 60 * 60
    private static var runStart = Date()

    static func isSuiteEntry(_ name: String) -> Bool {
        let range = NSRange(name.startIndex..., in: name)
        return familyPattern.firstMatch(in: name, range: range) != nil
    }

    static func begin() {
        runStart = Date()
        sweep { created in runStart.timeIntervalSince(created) > staleAfter }
    }

    static func finish() {
        sweep { created in created >= runStart.addingTimeInterval(-1) }
    }

    @discardableResult
    static func sweep(where shouldRemove: (Date) -> Bool) -> Int {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey], options: []
        ) else { return 0 }
        var removed = 0
        for entry in entries where isSuiteEntry(entry.lastPathComponent) {
            guard let created = (try? entry.resourceValues(forKeys: [.creationDateKey]))?.creationDate,
                  shouldRemove(created) else { continue }
            if (try? fm.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
}

func testRegressionTempSweepOnlyMatchesSuiteEntries() {
    let ours = [
        "claude-visualizer-regression-0A1B2C3D-0000-4000-8000-000000000001",
        "opencode-000C2E17-451D-4E3F-B07C-A22E3028F3B6.db",
        "s127-machine-import-own-EDDFEB59-B05A-4562-972C-4D88402CA2DA",
        "visualizer-usage-ledger-cursor-B9B364AB-974F-4AC9-8763-5FA5792F925C",
        "fixture-0A1B2C3D-0000-4000-8000-000000000002.jsonl",
    ]
    let theirs = [
        "pytest-of-example",
        ".com.openai.codex",
        "_private_tmp_claude-501_-Users-example--code-visualizer_34d3_scratchpad_dd.lock",
        "hermes_voice",
        "opencode",  // no UUID: not a fixture this suite named
        "visualizer-fresh-clone.0o0rCd",
    ]
    for name in ours where !RegressionTempSweep.isSuiteEntry(name) {
        fputs("FAIL: the temp sweep must remove the suite's own entry \(name)\n", stderr)
        exit(1)
    }
    for name in theirs where RegressionTempSweep.isSuiteEntry(name) {
        fputs("FAIL: the temp sweep must never touch \(name)\n", stderr)
        exit(1)
    }
}
