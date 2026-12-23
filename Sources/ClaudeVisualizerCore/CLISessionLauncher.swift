import Foundation

/// #211. A launcher is a property of the native session, never a second
/// source of tokens. Keep just the association, not the event or its text.
enum CLISessionLauncher {
    static let localPrefix = "t3_launcher."
    static let progressPrefix = "t3_launcher_progress."
    static let peerPrefix = "machine_import.t3."

    static func prefix(_ installation: String) -> String {
        localPrefix + CLILedgerText.sha256Hex(installation) + "."
    }

    static func isT3(_ event: [String: Any], lane: CLILedgerLane, session: String) -> Bool {
        switch lane {
        case .claudeCode:
            let type = event["type"] as? String
            return (type == "assistant" || type == "user") && event["sessionId"] as? String == session
                && event["entrypoint"] as? String == "t3-code"
        case .codexCLI:
            guard event["type"] as? String == "session_meta", let payload = event["payload"] as? [String: Any] else { return false }
            return payload["id"] as? String == session && payload["originator"] as? String == "T3 Code"
        }
    }

    /// On upgrade the ledger has already read the launch records. Inspect
    /// complete lines at the head once, in bounded batches. Never rewind a
    /// measurement cursor or parse a transcript again for its usage.
    static func backfill(store: UsageLedgerStore, installation: String, files: [CLILedgerSourceFile],
                         isCancelled: () -> Bool) throws -> (changed: Bool, more: Bool) {
        let progress = progressPrefix + CLILedgerText.sha256Hex(installation)
        let after = try store.metadataValue(forKey: progress) ?? ""
        guard after != "done" else { return (false, false) }
        let candidates = files.filter { $0.parentSessionID == nil && $0.cursorID > after }.sorted { $0.cursorID < $1.cursorID }
        let base = prefix(installation)
        var metadata: [(String, String)] = []
        var remaining = 4 * 1024 * 1024
        var last = after
        for file in candidates.prefix(256) {
            if isCancelled() { return (false, true) }
            let size = Int(min(file.sizeBytes, file.lane == .claudeCode ? 16_384 : 65_536))
            if size > remaining { break }
            remaining -= size
            last = file.cursorID
            let key = base + file.cursorID
            guard size > 0, try store.metadataValue(forKey: key) == nil, matchesHead(file, bytes: size) else { continue }
            metadata.append((key, file.sessionID))
        }
        let more = candidates.last.map { $0.cursorID > last } ?? false
        let changed = !metadata.isEmpty
        metadata.append((progress, more ? last : "done"))
        try store.commitRebuild(.init(metadata: metadata))
        return (changed, more)
    }

    private static func matchesHead(_ file: CLILedgerSourceFile, bytes: Int) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: bytes) else { return false }
        let marker = Data((file.lane == .claudeCode ? "\"entrypoint\"" : "\"originator\"").utf8)
        var start = head.startIndex
        while let end = head[start...].firstIndex(of: 10) {
            let line = head[start..<end]
            if line.range(of: marker) != nil,
               let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               isT3(event, lane: file.lane, session: file.sessionID) { return true }
            start = head.index(after: end)
        }
        return false
    }

    static func sessions(in facts: [UsageLedgerFact]) -> Set<String> {
        Set(facts.compactMap { $0.harness == .claudeCode || $0.harness == .codexCLI ? $0.childSessionID : nil })
    }
}

extension UsageLedgerStore {
    func localT3Sessions(_ installation: String) throws -> Set<String> {
        Set(try metadataValues(withPrefix: CLISessionLauncher.prefix(installation), limit: nil).map(\.1))
    }

    /// Never lend one machine's launch evidence to another machine's rows.
    func reportT3Sessions() throws -> [String: Set<String>] {
        var sessions: [String: Set<String>] = [:]
        if let pinned = try metadataValue(forKey: Self.localInstallationKey), let machine = try installationMachineID(pinned) {
            sessions[machine] = try localT3Sessions(pinned)
        }
        for (installation, list) in try metadataValues(withPrefix: CLISessionLauncher.peerPrefix, limit: nil) where !list.isEmpty {
            if let machine = try installationMachineID(installation) {
                sessions[machine, default: []].formUnion(list.split(separator: "\n").map(String.init))
            }
        }
        return sessions
    }
}
