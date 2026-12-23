import Foundation
import SQLite3

/// Bounded read-only session metadata for report labels. Only recorded
/// titles cross this boundary: T3 Code's thread title, which names a session
/// here as it does in the live list (#206), else the tool's own, Codex
/// `thread_name` (session_index.jsonl) and Claude Code `custom-title` /
/// `ai-title` / `summary` records. Prompt and
/// assistant text are never used as a title. A transcript is re-read only when
/// its size or modification date changes.
public final class UsageSessionMetadata: @unchecked Sendable {
    public static let shared = UsageSessionMetadata()
    static let maximumFiles = 4000
    static let headBytes = 16 * 1024
    static let tailBytes = 64 * 1024

    private struct FileStamp: Equatable { let size: Int; let modified: Date }
    private let lock = NSLock()
    private var cachedAt = Date.distantPast
    private var cached: [UsageReportDashboard.SessionDirectoryEntry] = []
    private var perFile: [String: (stamp: FileStamp, entry: UsageReportDashboard.SessionDirectoryEntry?)] = [:]
    private let sources: SourceRegistry?
    private let minimumInterval: TimeInterval
    /// T3 Code's titles, from the same home as the tools' files.
    private var t3: (home: URL, titles: T3ThreadTitles)?

    public init(home: URL? = nil, minimumInterval: TimeInterval = 60, registry: SourceRegistry? = nil) {
        self.sources = registry ?? home.map { SourceRegistry(environment: [:], homeURL: $0) }
        self.minimumInterval = minimumInterval
    }

    public func directory(now: Date = Date()) -> [UsageReportDashboard.SessionDirectoryEntry] {
        lock.lock(); defer { lock.unlock() }
        if now.timeIntervalSince(cachedAt) < minimumInterval { return cached }
        let sources = self.sources ?? SourceRegistry.current
        var titles: [String: String] = [:]
        for source in sources.all(.codex) {
            for row in Self.objects(source.root.appendingPathComponent("session_index.jsonl"), maximumBytes: 8 * 1024 * 1024, tail: false) {
                if let id = row["id"] as? String, let title = Self.cleanTitle(row["thread_name"]) { titles[id] = title }
            }
        }
        var entries: [String: UsageReportDashboard.SessionDirectoryEntry] = [:]
        var seen = Set<String>()
        for source in sources.all(.codex) {
            for root in ["sessions", "archived_sessions"] {
                for url in Self.files(source.root.appendingPathComponent(root)) {
                    seen.insert(url.path)
                    guard var entry = cachedEntry(url, read: Self.codexEntry) else { continue }
                    if let title = titles[entry.rawID] { entry = entry.with(title: title) }
                    entries[entry.rawID] = entry
                }
            }
        }
        for (id, title) in titles where entries[id] == nil {
            entries[id] = .init(rawID: id, tool: "Codex CLI", group: nil, title: title, startedAt: nil, isDelegated: false)
        }
        for source in sources.all(.claude) {
            for url in Self.files(source.root.appendingPathComponent("projects")) {
                seen.insert(url.path)
                if let entry = cachedEntry(url, read: Self.claudeEntry) { entries[entry.rawID] = entry }
            }
        }
        for entry in Self.hermesEntries(registry: sources) where entries[entry.rawID] == nil { entries[entry.rawID] = entry }
        if t3?.home != sources.homeURL { t3 = (sources.homeURL, T3ThreadTitles(home: sources.homeURL)) }
        for (provider, tool) in [("claude", "Claude Code"), ("codex", "Codex CLI")] {
            let ids = entries.values.filter { $0.tool == tool }.map(\.rawID)
            for (id, raw) in t3?.titles.titles(provider: provider, sessionIDs: ids) ?? [:] {
                if let title = Self.cleanTitle(raw), let entry = entries[id] { entries[id] = entry.with(title: title) }
            }
        }
        perFile = perFile.filter { seen.contains($0.key) }
        cached = entries.values.sorted { $0.rawID < $1.rawID }
        cachedAt = now
        return cached
    }

    private func cachedEntry(_ url: URL, read: (URL) -> UsageReportDashboard.SessionDirectoryEntry?) -> UsageReportDashboard.SessionDirectoryEntry? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let stamp = FileStamp(size: size, modified: modified)
        if let hit = perFile[url.path], hit.stamp == stamp { return hit.entry }
        let entry = read(url)
        perFile[url.path] = (stamp, entry)
        return entry
    }

    static func codexEntry(_ url: URL) -> UsageReportDashboard.SessionDirectoryEntry? {
        guard let row = objects(url, maximumBytes: headBytes, tail: false).first,
              row["type"] as? String == "session_meta", let payload = row["payload"] as? [String: Any],
              let id = payload["id"] as? String else { return nil }
        return .init(rawID: id, tool: "Codex CLI", group: nil, title: nil,
                     startedAt: date(payload["timestamp"] ?? row["timestamp"]), isDelegated: false,
                     project: UsageProjectResolver.shared.projectID(forSessionDirectory: payload["cwd"] as? String))
    }

    /// Claude Code repeats its title records through the transcript; a custom
    /// (user-chosen) title wins over the generated one, the latest of each kind.
    static func claudeEntry(_ url: URL) -> UsageReportDashboard.SessionDirectoryEntry? {
        let id = url.deletingPathExtension().lastPathComponent
        let head = objects(url, maximumBytes: headBytes, tail: false)
        let rows = head + objects(url, maximumBytes: tailBytes)
        func latest(_ type: String, _ key: String) -> String? {
            rows.last { $0["type"] as? String == type }.flatMap { cleanTitle($0[key]) }
        }
        let title = latest("custom-title", "customTitle") ?? latest("ai-title", "aiTitle") ?? latest("summary", "summary")
        let first = head.first { $0["timestamp"] != nil }
        let cwd = head.lazy.compactMap { $0["cwd"] as? String }.first
        return .init(rawID: id, tool: "Claude Code", group: nil, title: title,
                     startedAt: date(first?["timestamp"]), isDelegated: false,
                     project: UsageProjectResolver.shared.projectID(forSessionDirectory: cwd))
    }

    /// Hermes keeps its own session title (user-set or generated) in each
    /// profile's state.db. Read-only, bounded, metadata columns only.
    static func hermesEntries(registry: SourceRegistry) -> [UsageReportDashboard.SessionDirectoryEntry] {
        let databases = registry.all(.hermes).map { (profile: $0.profileName ?? "default", path: $0.root.appendingPathComponent("state.db").path) }
        var result: [UsageReportDashboard.SessionDirectoryEntry] = []
        for (profile, path) in databases where FileManager.default.fileExists(atPath: path) {
            var db: OpaquePointer?
            guard sqlite3_open_v2("file:" + path + "?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }; continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 200)
            var statement: OpaquePointer?
            let sql = "SELECT id, title, started_at, parent_session_id FROM sessions ORDER BY started_at DESC LIMIT 20000;"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let raw = sqlite3_column_text(statement, 0) else { continue }
                let id = String(cString: raw)
                let title = sqlite3_column_text(statement, 1).map { String(cString: $0) }.flatMap { cleanTitle($0) }
                let started = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
                let delegated = sqlite3_column_type(statement, 3) != SQLITE_NULL
                result.append(.init(rawID: id, tool: "Hermes", group: profile, title: title, startedAt: started, isDelegated: delegated))
            }
        }
        return result
    }

    static func cleanTitle(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return SessionFolderName.title(trimmed)
    }

    static func files(_ root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else { return [] }
        var result: [URL] = []
        while result.count < maximumFiles, let url = enumerator.nextObject() as? URL {
            if url.pathExtension == "jsonl" { result.append(url) }
        }
        return result
    }

    static func date(_ raw: Any?) -> Date? {
        guard let value = raw as? String else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let result = iso.date(from: value) { return result }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: value)
    }

    /// Head read (`tail: false`) drops a cut final line; tail read skips files
    /// the head read already covered and drops the cut first line.
    static func objects(_ url: URL, maximumBytes: Int, tail: Bool = true) -> [[String: Any]] {
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        var discardFirst = false
        if tail {
            guard let size = try? file.seekToEnd() else { return [] }
            if size <= UInt64(headBytes) { return [] }
            if size > UInt64(maximumBytes) { try? file.seek(toOffset: size - UInt64(maximumBytes)); discardFirst = true }
            else { try? file.seek(toOffset: 0) }
        }
        guard let data = try? file.read(upToCount: maximumBytes) else { return [] }
        var lines = data.split(separator: 10, omittingEmptySubsequences: true)
        if discardFirst && !lines.isEmpty { lines.removeFirst() }
        if !tail, data.count == maximumBytes, !lines.isEmpty { lines.removeLast() }
        return lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }
}

extension UsageReportDashboard.SessionDirectoryEntry {
    func with(title: String) -> Self {
        .init(rawID: rawID, tool: tool, group: group, title: title, startedAt: startedAt, isDelegated: isDelegated, project: project)
    }
}
