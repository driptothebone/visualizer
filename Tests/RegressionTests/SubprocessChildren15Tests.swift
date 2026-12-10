import Foundation
import ClaudeVisualizerCore

// Issue #15: a Claude Code session ran a script that started Claude Code ten
// times as a subprocess, each child in a fresh temporary folder. Every child
// was a Claude Code root: a row, a count, Recent Events entries, and an
// Available row once it stopped working. Each child's transcript names its
// parent in a `derived-from` record (`via: "subprocess"`); its live record
// cannot tell it apart. One Core rule, `SubprocessChildRules.owners`, now
// decides for the Mac scanner and the Linux collector: a child whose parent
// is listed goes under that parent as a headless `process` agent; a child
// whose parent is not listed stays a root. The behaviour is tested in
// Tests/HermesIncrementalReadTests/SubprocessChildren15Tests.swift (Core
// rule, parser, the Mac's event, notification and count rules) and
// Tests/CollectorLinuxTests/LinuxSubprocessChildrenTests.swift (collector,
// peer payload). This file checks the app wiring.

private func subprocessChildrenExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: subprocess children (#15): \(message)\n", stderr)
        exit(1)
    }
}

private func testTheRuleListsChildrenUnderAListedParentOnly() {
    let owners = SubprocessChildRules.owners([
        SubprocessChildRules.Run(id: "parent", parentSessionId: nil),
        SubprocessChildRules.Run(id: "child", parentSessionId: "parent"),
        SubprocessChildRules.Run(id: "orphan", parentSessionId: "not-listed"),
    ])
    subprocessChildrenExpect(owners == ["child": "parent"],
                             "only a child of a listed session leaves the roots (got \(owners))")
}

private func testTheScannerAndTheCollectorUseTheOneRule() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func read(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let scanner = read("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    let collector = read("Sources/VisualizerCollectorKit/ClaudeCodeCollector.swift")
    subprocessChildrenExpect(!scanner.isEmpty && !collector.isEmpty,
                             "SessionScanner.swift and ClaudeCodeCollector.swift are readable")
    func count(_ text: String, _ needle: String) -> Int { text.components(separatedBy: needle).count - 1 }
    func offset(_ text: String, _ needle: String) -> Int? {
        text.range(of: needle).map { text.distance(from: text.startIndex, to: $0.lowerBound) }
    }

    subprocessChildrenExpect(count(scanner, "SubprocessChildRules.owners(") == 1,
                             "the scanner decides with the shared rule")
    subprocessChildrenExpect(scanner.contains("subprocessParents[session.id] = parserState.subprocessParentSessionId"),
                             "the scanner reads each row's parent from its transcript's parser state")
    let grouping = "activeSessions = groupSameCwdSessions(activeSessions.filter { subprocessOwners[$0.id] == nil })"
    let attach = "activeSessions = attachSubprocessChildren(subprocessChildren, owners: subprocessOwners, to: activeSessions)"
    // Children leave the roots before the grouped-pid owners (SDK runs a
    // child starts), Recent Events, notifications, counts and the export read
    // them.
    if let ownersAt = offset(scanner, "SubprocessChildRules.owners("),
       let groupingAt = offset(scanner, grouping),
       let attachAt = offset(scanner, attach),
       let pidOwnersAt = offset(scanner, "groupedChildPidOwners = childPidOwners"),
       let eventsAt = offset(scanner, "recordRecentEvents(\n            previous: prevSessionsSnapshot"),
       let publishAt = offset(scanner, "if claudeScanGate.admit(activeSessions) { sessions = activeSessions }") {
        subprocessChildrenExpect(ownersAt < groupingAt && groupingAt < attachAt && attachAt < pidOwnersAt
                                 && pidOwnersAt < eventsAt && eventsAt < publishAt,
                                 "children are listed under their parent before anything reads the roots")
    } else {
        subprocessChildrenExpect(false, "the scanner's grouping, attach and publication lines are present")
    }
    // Review pass 1: both kinds of headless child read their activity
    // through the one Core rule, with their kind and their own active agents.
    subprocessChildrenExpect(count(scanner, "headlessChildAgent(\n                    from: child, kind: .sameFolder, displayName:") == 1
                             && count(scanner, "headlessChildAgent(\n                    from: child, kind: .subprocess, displayName:") == 1,
                             "same-cwd and subprocess children are built the same way, each with its kind")
    subprocessChildrenExpect(count(scanner, "ScannerDecisionRules.foldedClaudeChildActivity(") == 1
                             && scanner.contains("activeAgentCount: child.activeChildAgentCount")
                             && count(scanner, "claudeHeadlessChildIsWorking(") == 0,
                             "the scanner reads a headless child's turn and agents through the shared rule")

    subprocessChildrenExpect(count(collector, "SubprocessChildRules.owners(") == 1,
                             "the Linux collector decides with the same rule")
    subprocessChildrenExpect(collector.contains("var roots = groupSameCwd(rows.filter { subprocessOwners[$0.id] == nil }, now: now)"),
                             "the collector groups same-folder sessions without the children")
    subprocessChildrenExpect(count(collector, ".absorbHeadless(child, kind: .sameFolder, displayName:") == 1
                             && count(collector, ".absorbHeadless(child, kind: .subprocess,") == 1,
                             "the collector builds same-folder and subprocess children the same way, each with its kind")
    subprocessChildrenExpect(count(collector, "ScannerDecisionRules.foldedClaudeChildActivity(") == 1
                             && count(collector, "claudeHeadlessChildIsWorking(") == 0,
                             "the collector reads a headless child's activity through the shared rule")
}

// Review pass 1: a quiet busy subprocess child stays working (finding 1); a
// child whose own turn ended keeps working while an agent it started works
// (finding 2); a same-folder child keeps its tight quiet cutoff.
private func testAHeadlessChildKeepsTheWorkItShowsAsARoot() {
    let quiet = DomainTiming.`Claude`.headlessChildNoToolQuietWindow + 5
    let quietBusySubprocess = ScannerDecisionRules.foldedClaudeChildActivity(
        kind: .subprocess, currentTaskIsActive: true, hasPendingToolCall: false,
        jsonlFileAge: quiet, activeAgentCount: 0)
    subprocessChildrenExpect(quietBusySubprocess.isWorking && quietBusySubprocess.turnIsWorking,
                             "a subprocess child that is working as a root stays working through a quiet phase")
    let quietSameFolder = ScannerDecisionRules.foldedClaudeChildActivity(
        kind: .sameFolder, currentTaskIsActive: true, hasPendingToolCall: false,
        jsonlFileAge: quiet, activeAgentCount: 0)
    subprocessChildrenExpect(!quietSameFolder.isWorking, "a quiet same-folder child keeps the tight cutoff")
    let idleSubprocess = ScannerDecisionRules.foldedClaudeChildActivity(
        kind: .subprocess, currentTaskIsActive: false, hasPendingToolCall: false,
        jsonlFileAge: quiet, activeAgentCount: 0)
    subprocessChildrenExpect(!idleSubprocess.isWorking, "a genuinely idle subprocess child is idle")
    for kind in [ScannerDecisionRules.FoldedClaudeChild.subprocess, .sameFolder] {
        let delegating = ScannerDecisionRules.foldedClaudeChildActivity(
            kind: kind, currentTaskIsActive: false, hasPendingToolCall: false,
            jsonlFileAge: quiet, activeAgentCount: 1)
        subprocessChildrenExpect(delegating.isWorking && !delegating.turnIsWorking,
                                 "an idle child with a running agent stays working (\(kind))")
    }
}

func runSubprocessChildren15Tests() {
    testTheRuleListsChildrenUnderAListedParentOnly()
    testTheScannerAndTheCollectorUseTheOneRule()
    testAHeadlessChildKeepsTheWorkItShowsAsARoot()
    print("Subprocess children (#15) checks passed")
}
