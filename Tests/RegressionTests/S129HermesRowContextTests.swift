import ClaudeVisualizerCore
import Foundation

// s129 — owner report: during J001's Telegram session reset the dashboard showed
// J001 as "Available · 7K" while the Hermes header said "1 in use" and J001 sat
// in the alphabetical idle roster. The row showed any context reading as live,
// but "in use" also requires an OPEN session, so an ended session with a
// reading looked in use and sorted idle. One rule now drives both.

private func s129RowContextExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func runS129HermesRowContextTests() {
    typealias R = HermesRosterRules
    let ended = Date(timeIntervalSinceReferenceDate: 811_000_000)

    // J001 at the reset: alive, idle, 7K reading, session ended.
    s129RowContextExpect(!R.carriesLiveContext(isWorking: false, endedAt: ended),
                         "an ended, idle session's reading is not shown as live context")
    s129RowContextExpect(R.carriesLiveContext(isWorking: false, endedAt: nil),
                         "an open session's reading is live context")
    s129RowContextExpect(R.carriesLiveContext(isWorking: true, endedAt: ended),
                         "a working row always shows its context")

    // The invariant the owner saw broken: for every alive row, showing live
    // context means counting as in use (so the label, bar and order agree).
    for isWorking in [false, true] {
        for endedAt in [nil, ended] {
            let shown = R.carriesLiveContext(isWorking: isWorking, endedAt: endedAt)
            let contextUsed: Int? = shown ? 7_000 : nil
            let engaged = R.isEngaged(hasActiveWork: isWorking, isAlive: true, contextUsed: contextUsed, endedAt: endedAt)
            s129RowContextExpect(!shown || engaged,
                                 "a row showing live context is in use (working=\(isWorking), ended=\(endedAt != nil))")
        }
    }

    // The Hermes row builder gates its live usage on the shared rule and keeps
    // the ended reading for the runtime details.
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let service = (try? sourceText(contentsOf: root.appendingPathComponent(
        "visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift"), encoding: .utf8)) ?? ""
    let row = (try? sourceText(contentsOf: root.appendingPathComponent(
        "visualizer/visualizer/ClaudeVisualizer/Views/DetailSessionRowView.swift"), encoding: .utf8)) ?? ""
    s129RowContextExpect(service.contains("HermesRosterRules.carriesLiveContext(isWorking: isWorking, endedAt: row.endedAt)")
                            && service.contains("!model.isEmpty, showsLiveContext {")
                            && service.contains("session.contextAtEnd = used"),
                         "makeSession shows context live only under the shared rule and keeps the ended reading")
    s129RowContextExpect(row.contains("runtimeRow(\"Context at end\""),
                         "the runtime details still show an ended session's last context")
}
