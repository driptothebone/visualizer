import Foundation
import SQLite3

/// Local attribution metadata, never a measurement. No message content, paths or
/// tool arguments survive this boundary. Session ancestry is not delegation:
/// Hermes continuations also have parents, so source must be `subagent` too.
public struct UsageSessionAttribution: Codable, Equatable, Sendable {
    public let installationID: String
    public let profileID: String
    public let sessionID: String
    public let repositories: [String]
    public let isSubagent: Bool
    public let parentSessionID: String?
    public let startedAtMs: Int64?
    public var harness: String? = nil
}

public enum UsageSessionAttributionReader {
    private final class ReadBudget {
        let deadline = Date().addingTimeInterval(10)
    }
    private static let pathKeys: Set<String> = ["path", "file_path", "filePath", "workdir", "work_dir", "cwd", "target_file", "directory"]
    private static let tools: Set<String> = ["terminal", "patch", "read_file", "write_file", "search_files", "execute_code", "multi_tool_use.parallel"]

    /// A quoted absolute path literal inside execute_code. Bounded and
    /// single-line, never starting `//` and never holding a backslash: code
    /// comments and escaped text in big code blobs used to match as multi-KB
    /// "paths", each walked up folder by folder on disk (1.5.10 idle CPU).
    private static let codePathRegex = try? NSRegularExpression(pattern: "[\"'](/[^/\"'\\\\\\n][^\"'\\\\\\n]{0,510})[\"']")

    public static func repositories(toolCalls: String, resolver: UsageProjectResolver = .shared) -> [String] {
        guard let data = toolCalls.data(using: .utf8), data.count <= 1_048_576,
              let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var paths = Set<String>()
        func arguments(_ raw: Any, depth: Int) {
            guard depth < 16 else { return }
            if let values = raw as? [Any] { for value in values { arguments(value, depth: depth + 1) }; return }
            guard let object = raw as? [String: Any] else { return }
            for (key, value) in object {
                if pathKeys.contains(key), let path = value as? String, path.hasPrefix("/") { paths.insert(path) }
                if key == "code", let code = value as? String {
                    // execute_code wraps file/terminal calls in Python. Only
                    // quoted absolute path literals, never arbitrary prose.
                    let regex = codePathRegex
                    for match in regex?.matches(in: code, range: NSRange(code.startIndex..., in: code)) ?? [] {
                        if let range = Range(match.range(at: 1), in: code) { paths.insert(String(code[range])) }
                    }
                }
                if key == "calls" || key == "tool_uses" { calls(value, depth: depth + 1) }
            }
        }
        func calls(_ raw: Any, depth: Int) {
            guard depth < 16 else { return }
            if let list = raw as? [Any] { for call in list { calls(call, depth: depth + 1) }; return }
            guard let object = raw as? [String: Any] else { return }
            let function = object["function"] as? [String: Any] ?? object
            let name = (function["name"] ?? function["recipient_name"]) as? String ?? ""
            let tool = name.hasPrefix("functions.") ? String(name.dropFirst(10)) : name
            guard tools.contains(tool) else { return }
            let rawArgs = function["arguments"] ?? function["parameters"] ?? [:]
            if let text = rawArgs as? String, let bytes = text.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: bytes) {
                arguments(parsed, depth: depth + 1)
            } else { arguments(rawArgs, depth: depth + 1) }
        }
        calls(root, depth: 0)
        return Array(Set(paths.compactMap { resolver.projectID(forWorkingDirectory: $0)?.lowercased() })).sorted()
    }

    /// Per-database progress through `messages`. Hermes appends messages, so a
    /// busy profile only needs the rows added since the last round; re-parsing
    /// every tool call each round (110k rows in a measured project) was Visualizer's largest
    /// idle CPU cost (1.5.10). A lower max id or a new file means a restore:
    /// start over.
    private final class ToolScanCache: @unchecked Sendable {
        struct Entry { var fileNumber: UInt64; var lastMessageID: Int64; var touched: [String: Set<String>] }
        static let shared = ToolScanCache()
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        func get(_ key: String) -> Entry? { lock.lock(); defer { lock.unlock() }; return entries[key] }
        func set(_ key: String, _ entry: Entry?) { lock.lock(); entries[key] = entry; lock.unlock() }
    }

    public static func read(databasePath: String, profileID: String, installationID: String) -> [UsageSessionAttribution]? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }; return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        let budget = ReadBudget()
        sqlite3_progress_handler(db, 10_000, { context in
            guard let context else { return 1 }
            return Date() >= Unmanaged<ReadBudget>.fromOpaque(context).takeUnretainedValue().deadline ? 1 : 0
        }, Unmanaged.passUnretained(budget).toOpaque())
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        guard let columns = HermesLedgerSourceReader.tableColumns(db, table: "sessions"), columns.contains("id") else { return nil }
        let projection = ["id", "source", "parent_session_id", "started_at"].map { columns.contains($0) ? $0 : "NULL" }.joined(separator: ",")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT \(projection) FROM sessions LIMIT 100001", -1, &statement, nil) == SQLITE_OK, let sessions = statement else { return nil }
        defer { sqlite3_finalize(sessions) }
        let deadline = budget.deadline
        var records: [String: UsageSessionAttribution] = [:]
        var sessionStatus = sqlite3_step(sessions)
        while sessionStatus == SQLITE_ROW {
            defer { sessionStatus = sqlite3_step(sessions) }
            guard records.count < 100_000, Date() < deadline, let id = HermesLedgerSourceReader.text(sessions, 0) else { return nil }
            guard HermesLedgerSourceReader.identifierIsUnusable(id) == nil else { continue }
            let parent = HermesLedgerSourceReader.text(sessions, 2).flatMap { HermesLedgerSourceReader.identifierIsUnusable($0) == nil ? $0 : nil }
            let source = HermesLedgerSourceReader.text(sessions, 1)
            let start = HermesLedgerSourceReader.milliseconds(fromEpochSeconds: HermesLedgerSourceReader.double(sessions, 3))
            records[id] = .init(installationID: installationID, profileID: profileID, sessionID: id, repositories: [],
                                isSubagent: source == "subagent" && parent != nil, parentSessionID: parent, startedAtMs: start)
        }
        guard sessionStatus == SQLITE_DONE else { return nil }
        let messageColumns: Set<String>
        switch HermesLedgerSourceReader.tableColumnsResult(db, table: "messages") {
        case .success(let columns): messageColumns = columns
        case .failure: return nil // unreadable is not deterministic absence
        }
        guard messageColumns.contains("tool_calls"), messageColumns.contains("session_id") else { return Array(records.values) }
        let cacheKey = databasePath + "\u{1F}" + profileID + "\u{1F}" + installationID
        let fileNumber = ((try? FileManager.default.attributesOfItem(atPath: databasePath))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let hasID = messageColumns.contains("id")
        var cached = hasID ? ToolScanCache.shared.get(cacheKey) : nil
        if let entry = cached, entry.fileNumber != fileNumber { cached = nil }
        if let entry = cached {
            var maxStatement: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(id), 0) FROM messages", -1, &maxStatement, nil) == SQLITE_OK, let maxRow = maxStatement {
                if sqlite3_step(maxRow) != SQLITE_ROW || sqlite3_column_int64(maxRow, 0) < entry.lastMessageID { cached = nil }
                sqlite3_finalize(maxRow)
            } else { cached = nil }
        }
        let since = cached?.lastMessageID ?? 0
        let sql = hasID
            ? "SELECT session_id, tool_calls, id FROM messages WHERE tool_calls IS NOT NULL AND id > \(since) ORDER BY id LIMIT 200001"
            : "SELECT session_id, tool_calls FROM messages WHERE tool_calls IS NOT NULL LIMIT 200001"
        var toolStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &toolStatement, nil) == SQLITE_OK, let messages = toolStatement else { return nil }
        defer { sqlite3_finalize(messages) }
        var touched: [String: Set<String>] = cached?.touched ?? [:], count = 0, bytes = 0, lastID = since
        var messageStatus = sqlite3_step(messages)
        while messageStatus == SQLITE_ROW {
            defer { messageStatus = sqlite3_step(messages) }
            count += 1; bytes += Int(sqlite3_column_bytes(messages, 1))
            guard count <= 200_000, bytes <= 64 * 1024 * 1024, sqlite3_column_bytes(messages, 1) <= 1_048_576, Date() < deadline else {
                // Over this round's budget. With an id cursor the work done so
                // far is kept and the next round resumes after it, so a large
                // profile catches up over a few rounds instead of failing and
                // restarting forever. Nothing is published until caught up.
                if hasID, lastID > since, sqlite3_column_bytes(messages, 1) <= 1_048_576 {
                    ToolScanCache.shared.set(cacheKey, .init(fileNumber: fileNumber, lastMessageID: lastID, touched: touched))
                } else {
                    AttributionBackoff.shared.overBudget(databasePath)
                }
                return nil
            }
            if hasID { lastID = max(lastID, sqlite3_column_int64(messages, 2)) }
            guard let id = HermesLedgerSourceReader.text(messages, 0), let calls = HermesLedgerSourceReader.text(messages, 1) else { continue }
            touched[id, default: []].formUnion(repositories(toolCalls: calls))
        }
        guard messageStatus == SQLITE_DONE else {
            // The time budget interrupts the step itself (SQLITE_INTERRUPT).
            // Rows are read in id order, so everything folded so far is
            // complete: keep it and resume next round. Any other error
            // starts over.
            if hasID, messageStatus == SQLITE_INTERRUPT, lastID > since {
                ToolScanCache.shared.set(cacheKey, .init(fileNumber: fileNumber, lastMessageID: lastID, touched: touched))
            } else {
                ToolScanCache.shared.set(cacheKey, nil)
            }
            return nil
        }
        if hasID { ToolScanCache.shared.set(cacheKey, .init(fileNumber: fileNumber, lastMessageID: lastID, touched: touched)) }
        return records.values.map { .init(installationID: $0.installationID, profileID: $0.profileID, sessionID: $0.sessionID,
            repositories: (touched[$0.sessionID] ?? []).sorted(), isSubagent: $0.isSubagent, parentSessionID: $0.parentSessionID, startedAtMs: $0.startedAtMs) }
    }
}

extension UsageLedgerStore {
    public func recordSessionAttribution(installationID: String, profileID: String, sessionID: String, parentSessionID: String, harness: UsageHarness, startedAtMs: Int64?) throws {
        guard UsageProjectAssignments.parse(profileID + "=project") != nil else { return }
        var record = UsageSessionAttribution(installationID: installationID, profileID: profileID, sessionID: sessionID, repositories: [], isSubagent: true, parentSessionID: parentSessionID, startedAtMs: startedAtMs)
        record.harness = harness.rawValue
        let key = "session_attribution." + ReadOnlyPseudonym.make("cli-subagent", raw: installationID + ":" + harness.rawValue + ":" + sessionID)
        if startedAtMs == nil, let existing = try metadataValue(forKey: key),
           let prior = try? JSONDecoder().decode(UsageSessionAttribution.self, from: Data(existing.utf8)), prior.startedAtMs != nil { return }
        let value = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        if try metadataValue(forKey: key) != value { try commitRebuild(.init(metadata: [(key, value)])) }
    }

    /// Every recorded attribution (#231): one row per session, so the ledger
    /// itself bounds them. The old 1,000-row cap dropped an arbitrary
    /// (hash-ordered) subset of subagents from history.
    public func hermesAttributionMetadata() throws -> [UsageSessionAttribution] {
        try metadataValues(withPrefix: "session_attribution.", limit: nil).compactMap { _, value in
            try? JSONDecoder().decode(UsageSessionAttribution.self, from: Data(value.utf8))
        }
    }

    public func refreshHermesAttribution(databasePath: String, profileID: String, installationID: String) throws {
        let namespace = ReadOnlyPseudonym.make("attribution", raw: installationID + ":" + profileID)
        let marker = "session_attribution_stamp." + namespace
        let fm = FileManager.default
        let stamp = [databasePath, databasePath + "-wal"].map { path -> String in
            let attrs = try? fm.attributesOfItem(atPath: path)
            return "\(attrs?[.size] ?? 0):\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: ";")
        // A database too large for the bounded read fails the same way every
        // round; re-reading it each time was a steady CPU drain for nothing.
        guard !AttributionBackoff.shared.isBackingOff(databasePath) else { return }
        guard try metadataValue(forKey: marker) != stamp,
              let records = UsageSessionAttributionReader.read(databasePath: databasePath, profileID: profileID, installationID: installationID) else { return }
        SettledWork.shared.add(.attributionReads)
        // #150: a working agent moves its database every round, and every
        // record (one per session, thousands) plus every repository name and
        // resolution was encoded, hashed and looked up again each time, only to
        // find the ledger already held it. What this process last saw stored
        // is remembered, so only what changed is checked.
        let known = AttributionWriteMemo.shared.view(ledger: path + "\u{1F}" + String(UsageLedgerHistoryRebuild.ledgerFileNumber(self)))
        var learned = AttributionWriteMemo.Learned()
        var metadata: [(String, String)] = []
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for record in records {
            let recordKey = namespace + ":" + record.sessionID
            if known.records[recordKey] == record { continue }
            SettledWork.shared.add(.attributionChecks)
            let key = "session_attribution." + ReadOnlyPseudonym.make("session", raw: namespace + ":" + record.sessionID)
            let value = String(decoding: try encoder.encode(record), as: UTF8.self)
            if try metadataValue(forKey: key) != value { metadata.append((key, value)) }
            learned.records[recordKey] = record
        }
        // Only entries whose stored value differs: re-saving all ~10k
        // repository resolutions on every round rewrote ~600 KB of the ledger
        // each time a busy agent's database moved (1.5.10 idle disk writes).
        for name in UsageProjectResolver.shared.gitProjectNames {
            let key = "git_project." + name.lowercased()
            if known.names[key] == name { continue }
            SettledWork.shared.add(.attributionChecks)
            if try metadataValue(forKey: key) != name { metadata.append((key, name)) }
            learned.names[key] = name
        }
        for (key, identity) in UsageProjectResolver.shared.recordedRepositories {
            // #200: a later walk's time alone is saved at most once a day.
            if let saved = known.resolutions[key], !identity.needsSaving(over: saved) { continue }
            SettledWork.shared.add(.attributionChecks)
            if let update = try gitResolutionUpdate(key: key, identity: identity) { metadata.append(update) }
            learned.resolutions[key] = identity
        }
        metadata.append((marker, stamp))
        try commitRebuild(.init(metadata: metadata))
        // Learned only when that commit is durable on its own: inside a
        // caller's transaction it could still roll back, and then the ledger
        // would not hold what the memo claims.
        if isAutocommitting {
            AttributionWriteMemo.shared.learn(learned, ledger: known.ledger)
        }
    }
}

/// #150: the attribution metadata this process last saw stored in (or wrote
/// to) one ledger file: per-session records, repository names and
/// resolutions. A value equal to the remembered one needs no encode, hash or
/// lookup. Bounded; dropped whole past `capacity` and relearned.
final class AttributionWriteMemo: @unchecked Sendable {
    struct Learned {
        var records: [String: UsageSessionAttribution] = [:]
        var names: [String: String] = [:]
        var resolutions: [String: UsageProjectResolver.RepositoryIdentity] = [:]
        var count: Int { records.count + names.count + resolutions.count }
    }

    struct View {
        let ledger: String
        let records: [String: UsageSessionAttribution]
        let names: [String: String]
        let resolutions: [String: UsageProjectResolver.RepositoryIdentity]
    }

    static let shared = AttributionWriteMemo()
    static let capacity = 200_000

    private let lock = NSLock()
    private var ledger = ""
    private var known = Learned()

    func view(ledger: String) -> View {
        lock.lock(); defer { lock.unlock() }
        guard ledger == self.ledger else { return View(ledger: ledger, records: [:], names: [:], resolutions: [:]) }
        return View(ledger: ledger, records: known.records, names: known.names, resolutions: known.resolutions)
    }

    func learn(_ learned: Learned, ledger: String) {
        lock.lock(); defer { lock.unlock() }
        if ledger != self.ledger || known.count + learned.count > Self.capacity {
            self.ledger = ledger
            known = Learned()
        }
        known.records.merge(learned.records) { _, new in new }
        known.names.merge(learned.names) { _, new in new }
        known.resolutions.merge(learned.resolutions) { _, new in new }
    }
}

/// Remembers profiles whose tool-call read exceeded its bounds. Such a read
/// returns nothing and writes nothing, so skipping it for a while changes no
/// stored or shown value; it only stops repeating the same failed work.
final class AttributionBackoff: @unchecked Sendable {
    static let shared = AttributionBackoff()
    static let interval: TimeInterval = 30 * 60
    private let lock = NSLock()
    private var failedAt: [String: Date] = [:]
    func overBudget(_ path: String, now: Date = Date()) { lock.lock(); failedAt[path] = now; lock.unlock() }
    func isBackingOff(_ path: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let at = failedAt[path] else { return false }
        if now.timeIntervalSince(at) < Self.interval { return true }
        failedAt[path] = nil; return false
    }
}
