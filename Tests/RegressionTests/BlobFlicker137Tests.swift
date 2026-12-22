import Foundation
import ClaudeVisualizerCore

// Issue #137: on a Mac a live Claude session's blob left Blob World and came
// back twelve times in five minutes (one root, missing from this Mac's own
// export for 1-5 polls at a time, in working and in available). Claude Code
// rewrites `sessions/<pid>.json` in place on every status change (truncate,
// then write); a full scan that read it in between found it empty or cut off
// and dropped the session for that scan (and finalized it as ended). The scan
// now keeps the last good record of a live process across such a read.
// The Core rules and a replay through the Linux Claude reader run on Linux
// (Tests/CollectorLinuxTests/LinuxTornRecord*Tests.swift); this file replays
// the scanner's pre-pass decisions and checks the app wiring.

private func flickerExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: blob flicker (#137): \(message)\n", stderr)
        exit(1)
    }
}

private struct FlickerRecord: Equatable {
    let pid: Int
    let sessionId: String
    let status: String?
}

private func flickerRecord(_ json: [String: Any]) -> FlickerRecord? {
    guard let pid = json["pid"] as? Int, let sessionId = json["sessionId"] as? String else { return nil }
    return FlickerRecord(pid: pid, sessionId: sessionId, status: json["status"] as? String)
}

private func testFlickerScansKeepOneContinuousSession() {
    // The scanner's pre-pass for one record file over twelve scans: the
    // cache holds the last complete record; a scan uses what the rules give.
    func bytes(_ status: String) -> Data {
        Data(#"{"pid":7137,"sessionId":"alpha","status":"\#(status)","cwd":"/srv/accounts/alpha"}"#.utf8)
    }
    let scans: [Data] = [bytes("idle"), Data(), bytes("busy"), bytes("busy").prefix(30), Data(),
                         bytes("busy"), bytes("idle").prefix(5), bytes("idle"), Data(), Data(),
                         bytes("busy").dropLast(), bytes("idle")]
    var cache: FlickerRecord?
    var present: [Bool] = []
    for data in scans {
        let read = ClaudeSessionRecordRules.read(data, record: flickerRecord)
        let record = ClaudeSessionRecordRules.usableRecord(read, lastGood: cache, isAlive: { _ in true })
        if let record, ClaudeSessionRecordRules.isComplete(read) { cache = record }
        if record == nil { cache = nil }
        present.append(record?.sessionId == "alpha")
    }
    flickerExpect(present.allSatisfy { $0 },
                  "the live session is in every scan, mid-rewrite reads included (got \(present); was absent on every empty or cut-off read)")

    // The session really ended: its process is gone, or Claude removed the record.
    let ended = ClaudeSessionRecordRules.usableRecord(ClaudeSessionRecordRules.read(Data(), record: flickerRecord),
                                                      lastGood: cache, isAlive: { _ in false })
    flickerExpect(ended == nil, "an unfinished record of a process that exited is not held over")
    let removed = ClaudeSessionRecordRules.usableRecord(ClaudeSessionRecordRules.read(nil, record: flickerRecord),
                                                        lastGood: cache, isAlive: { _ in true })
    flickerExpect(removed == nil, "a removed record is a session that ended")
    let notARecord = ClaudeSessionRecordRules.usableRecord(ClaudeSessionRecordRules.read(Data("[]".utf8), record: flickerRecord),
                                                           lastGood: cache, isAlive: { _ in true })
    flickerExpect(notARecord == nil, "a complete document that is not a record is refused, as before")
}

private func testFlickerScannerReadsRecordsThroughTheRules() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let scanner = (try? sourceText(contentsOf: root.appendingPathComponent(
        "visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift"), encoding: .utf8)) ?? ""
    flickerExpect(!scanner.isEmpty, "SessionScanner.swift is readable")
    // Full-scan pre-pass, the one-second SDK pass, the fast scan's status
    // read and the listing's choice between two folders' records of one name
    // (#194): every reader of `sessions/<pid>.json` goes through the rules.
    let uses = scanner.components(separatedBy: "ClaudeSessionRecordRules.usableRecord(").count - 1
    flickerExpect(uses == 3 && scanner.contains("sessionCollisionRecords.usableRecord("),
                  "the four session-record readers use ClaudeSessionRecordRules (found \(uses) direct uses)")
    // Each falls back to a last good record of the same file: with T3 Code's
    // folders one name can be in two folders (#194).
    flickerExpect(scanner.components(separatedBy: "lastGood: lastGoodSessionRecord(file, path: path)").count - 1 == 2
                  && scanner.contains("lastGood: sessionCollisionRecords.lastGood(filePath) ?? cachedMeta?.meta")
                  && scanner.contains("fallback: cachedSessionMeta(file, path: path)?.meta")
                  && scanner.contains("let cachedMeta = cachedSessionMeta(file, path: filePath)")
                  && !scanner.contains("lastGood: sessionMetaCache["),
                  "each falls back to the last good record of the same file")
    flickerExpect(scanner.contains("if ClaudeSessionRecordRules.isComplete(read) {\n                    sessionMetaCache[file] = CachedSessionMeta("),
                  "only a complete record replaces the cached one, so a held-over record is read again next scan")
    flickerExpect(!scanner.contains("let startedAtMs = json[\"startedAt\"] as? Double else {\n                    sessionMetaCache.removeValue(forKey: file)"),
                  "the pre-pass no longer drops a session on a read that does not parse")
}

func runBlobFlicker137Tests() {
    testFlickerScansKeepOneContinuousSession()
    testFlickerScannerReadsRecordsThroughTheRules()
    print("Blob flicker (#137) checks passed")
}
