import Foundation
import ClaudeVisualizerCore

private func codexLivenessExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func runCodexLivenessTests() {
    runCodexInstallationIdentityTests()
    let root = "/fixture/.codex/sessions/"
    let id = "11111111-1111-1111-1111-111111111111"
    let old = root + "rollout-2026-10-10T10-00-00-\(id).jsonl"
    let resumed = root + "rollout-2026-10-11T10-00-00-\(id).jsonl"
    let selection = CodexRolloutVisibility.selectVisibleRollouts(
        recentPaths: [old, resumed, old],
        openPaths: [resumed],
        previousSessionIds: [id]
    )
    codexLivenessExpect(selection.visiblePaths == [resumed],
        "an owned resumed rollout must replace the older closed file with the same UUID")
    codexLivenessExpect(selection.missingSessionIds.isEmpty,
        "resuming the same UUID must not finalize the session")
    codexLivenessExpect(CodexRolloutVisibility.selectVisibleRollouts(
        recentPaths: [resumed, old], openPaths: [old], previousSessionIds: []
    ).visiblePaths == [old], "ownership must beat a newer closed duplicate too")
    codexLivenessExpect(CodexRolloutVisibility.selectVisibleRollouts(
        recentPaths: [old, resumed], openPaths: [], previousSessionIds: []
    ).visiblePaths == [resumed], "unowned duplicate selection must be deterministic and newest-prefixed")
    testCodexResumedParserStateStartsAtByteZero()
    testCodexIdleOwnershipAndSecurityBoundary()
    testCodexScannerLivenessWiring()
    print("Codex liveness regression checks passed")
}

private func testCodexIdleOwnershipAndSecurityBoundary() {
    let root = "/fixture/.codex/sessions/"
    let path = root + "rollout-2026-10-11T10-00-00-idle.jsonl"
    let owners = CodexRolloutVisibility.owningPids(fromLsof: "p123\nn\(path)\n", sessionsRoot: root)
    let selected = CodexRolloutVisibility.selectVisibleRollouts(
        recentPaths: [], openPaths: Set(owners.keys), previousSessionIds: ["idle"]
    )
    codexLivenessExpect(selected.visiblePaths == [path], "an old owned rollout must remain a scan candidate")
    let idle = CodexRolloutVisibility.selectDisplayableParsedRollouts(
        candidates: [.init(path: path, isOpen: true, currentTaskIsActive: false)], previousSessionIds: ["idle"]
    )
    codexLivenessExpect(idle.displaySessionIds == ["idle"], "recognized idle ownership must stay available")
    let absent = CodexRolloutVisibility.selectDisplayableParsedRollouts(
        candidates: [.init(path: path, isOpen: false, currentTaskIsActive: false)], previousSessionIds: ["idle"]
    )
    codexLivenessExpect(absent.displayPaths.isEmpty && absent.missingSessionIds == ["idle"],
        "verified closed inactive rollouts must not leave ghost rows")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-identity-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    do {
        let recognized = dir.appendingPathComponent(".codex/packages/standalone/releases/fixture/bin/codex")
        let arbitrary = dir.appendingPathComponent("arbitrary/bin/codex")
        for file in [recognized, arbitrary] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        codexLivenessExpect(CodexProcessIdentityRules.isTrustedExecutablePath(recognized.path, homeDirectory: dir.path),
            "the existing exact versioned standalone installation boundary must remain recognized")
        codexLivenessExpect(!CodexProcessIdentityRules.isTrustedExecutablePath(arbitrary.path, homeDirectory: dir.path),
            "an arbitrary executable named codex under the home must remain rejected")
    } catch {
        codexLivenessExpect(false, "could not create isolated identity fixture: \(error)")
    }
}

// These are wiring assertions, not substitutes for the real Core parser tests
// above or the exact scanner-fragment behavioral harness used for RED/GREEN.
private func testCodexScannerLivenessWiring() {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    do {
        let scanner = try String(contentsOf: repo.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift"), encoding: .utf8)
        codexLivenessExpect(scanner.contains("previousPath: codexJsonlPaths[sessionId]"),
            "full scan must use the real path-aware parser state selector")
        codexLivenessExpect(scanner.contains("for id in codexJsonlPaths.keys where !activeIds.contains(id) && !candidateIds.contains(id)"),
            "retained parser candidates must retain their file identity")
        codexLivenessExpect(scanner.contains("didComplete: !codexOpenSessionIds.contains(agent.id)"),
            "fast grouped child completion must follow ownership, as full scan does")
        codexLivenessExpect(scanner.contains("case .unavailable:\n            return") && scanner.contains("guard scannedCodexPid != nil else {"),
            "unavailable process observations must preserve state, while verified absence takes the clearing branch")
        codexLivenessExpect(scanner.contains("isAlive: rolloutOwnerPid != nil") && scanner.contains("didComplete: !child.isAlive"),
            "liveness and child export completion must remain tied to recognized ownership, not recent task activity")
    } catch {
        codexLivenessExpect(false, "could not read scanner wiring: \(error)")
    }
}

private func testCodexResumedParserStateStartsAtByteZero() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-liveness-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = dir.appendingPathComponent("old.jsonl")
        let resumed = dir.appendingPathComponent("resumed.jsonl")
        let oldLine = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"same-id\",\"cwd\":\"/old\"}}\n"
        let newLine = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"same-id\",\"cwd\":\"/new-longer-directory\"}}\n"
        try oldLine.write(to: old, atomically: true, encoding: .utf8)
        try (newLine + "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}\n").write(to: resumed, atomically: true, encoding: .utf8)
        let cached = CodexParserState()
        CodexParser.parseIncremental(from: old.path, into: cached)
        codexLivenessExpect(cached.cwd == "/old" && cached.byteOffset == oldLine.utf8.count,
            "the old rollout fixture must populate real incremental state")
        let next = CodexRolloutVisibility.parserState(
            existing: cached, previousPath: old.path, selectedPath: resumed.path
        )
        CodexParser.parseIncremental(from: resumed.path, into: next)
        codexLivenessExpect(next.cwd == "/new-longer-directory",
            "switching rollout paths must parse the resumed metadata from byte zero even when it grew")
        let retained = CodexRolloutVisibility.parserState(
            existing: next, previousPath: resumed.path, selectedPath: resumed.path
        )
        codexLivenessExpect(retained === next,
            "unchanged rollout identity must retain the incremental parser object")
        let offset = retained.byteOffset
        CodexParser.parseIncremental(from: resumed.path, into: retained)
        codexLivenessExpect(retained.byteOffset == offset && retained.cwd == "/new-longer-directory",
            "unchanged scans must not reparse or corrupt retained metadata")
        CodexParser.parseIncremental(from: dir.appendingPathComponent("unavailable.jsonl").path, into: retained)
        codexLivenessExpect(retained.byteOffset == offset && retained.cwd == "/new-longer-directory",
            "an unavailable file read must not fake truncation or erase the previous observation")
    } catch {
        codexLivenessExpect(false, "could not create isolated parser fixture: \(error)")
    }
}
