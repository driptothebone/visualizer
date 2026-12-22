import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Which status-line captures may count for the primary Claude account (#194).
///
/// visualizer's status-line command stores every Claude Code session's raw
/// status-line JSON as `rate-limits-<session>.json` in one shared folder, and
/// those files carry no account. An earlier release, started from a T3 Code
/// shell, could install that command in a Claude folder T3 Code keeps, which
/// can be signed in to a different account; visualizer leaves that entry
/// alone, so its captures keep arriving in the same folder. Each capture
/// carries Claude Code's `transcript_path`: the session's transcript, inside
/// the `projects` folder of the Claude folder the session runs with. That is
/// the evidence used here, decided before any merge or "newest" choice:
///
/// - a capture counts when its transcript is inside the primary Claude
///   folder, by its literal path or by its real path (a linked `~/.claude`
///   keeps working);
/// - a transcript whose literal path is inside another Claude folder
///   visualizer knows (T3 Code's own, a profile home), or anywhere in T3 Code's
///   own folder (`~/.t3`), never counts, even when that folder's `projects`
///   links back to the primary one: it can be signed in to another account;
/// - a capture with no usable `transcript_path` counts only while visualizer
///   knows no other Claude folder, as before this rule.
public struct ClaudeCaptureOwnership: Equatable, Sendable {
    /// The primary Claude folder, standardized.
    public let primary: String
    /// Its real path, when it resolves.
    public let primaryReal: String?
    /// The other Claude folders that exist, standardized.
    public let others: [String]
    /// Folders no counted transcript is spelled in, unless it is spelled in
    /// the primary folder itself: T3 Code's own folder, which can hold Claude
    /// folders visualizer does not list (one whose `projects` is a link).
    public let excludedTrees: [String]

    public init(primary: String, others: [String], excludedTrees: [String] = [],
                realPath: (String) -> String? = ClaudeCaptureOwnership.realPath) {
        let primary = Self.standardized(primary)
        self.primary = primary
        primaryReal = realPath(primary).map(Self.standardized)
        self.others = Array(Set(others.map(Self.standardized)).subtracting([primary])).sorted()
        self.excludedTrees = Array(Set(excludedTrees.map(Self.standardized))).sorted()
    }

    /// The primary Claude folder and every other Claude folder of `registry`
    /// that is there (T3 Code's own, Hermes profile homes).
    public init(registry: SourceRegistry, realPath: (String) -> String? = ClaudeCaptureOwnership.realPath) {
        let primary = registry.primary(.claude)
        self.init(primary: primary.root.path,
                  others: registry.all(.claude).filter { $0.id != primary.id && $0.health != .missing }.map(\.root.path),
                  excludedTrees: [registry.homeURL.appendingPathComponent(T3ProviderFolders.t3RelativePath).path],
                  realPath: realPath)
    }

    /// Whether one capture's bytes count for the primary account.
    public func counts(data: Data, realPath: (String) -> String? = ClaudeCaptureOwnership.realPath) -> Bool {
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return counts(transcriptPath: payload?["transcript_path"], realPath: realPath)
    }

    /// Whether a capture whose `transcript_path` is `value` counts for the
    /// primary account.
    public func counts(transcriptPath value: Any?, realPath: (String) -> String? = ClaudeCaptureOwnership.realPath) -> Bool {
        guard let raw = value as? String, raw.hasPrefix("/"), !raw.contains("\0"), raw.count <= 4096 else {
            // No evidence: as before when this is the only Claude folder.
            return others.isEmpty
        }
        let literal = Self.standardized(raw)
        if others.contains(where: { Self.isInside(literal, $0) }) { return false }
        if Self.isInside(literal, primary) { return true }
        if excludedTrees.contains(where: { Self.isInside(literal, $0) }) { return false }
        guard let primaryReal, let real = Self.resolved(literal, realPath: realPath) else { return false }
        return Self.isInside(real, primaryReal)
    }

    /// The real path of an existing file or folder.
    public static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func standardized(_ path: String) -> String {
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        return standard.count > 1 && standard.hasSuffix("/") ? String(standard.dropLast()) : standard
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    /// The transcript's real path, or its folder's when the file is gone.
    private static func resolved(_ path: String, realPath: (String) -> String?) -> String? {
        if let real = realPath(path) { return standardized(real) }
        let url = URL(fileURLWithPath: path)
        return realPath(url.deletingLastPathComponent().path).map {
            standardized(URL(fileURLWithPath: $0).appendingPathComponent(url.lastPathComponent).path)
        }
    }
}

/// The captures that count for the primary account, and whether they changed
/// since the last delivery (#194). A capture's content is read again only when
/// its modification date or the folders change; a round where only captures
/// that do not count changed reports no change, so the primary account's
/// reading is neither blanked nor saved again.
public struct ClaudeCapturePoll: Sendable {
    private var verdicts: [String: (modified: Date, counts: Bool)] = [:]
    private var verdictOwnership: ClaudeCaptureOwnership?
    private var lastDeliveredFiles: [String: Date]?
    private var lastDeliveredReadingsCountFrom: Date?

    public init() {}

    /// The counted files among `recentFiles` (path → modification date), or
    /// nil when neither they nor `readingsCountFrom` changed since the last
    /// delivery.
    public mutating func countedFilesIfChanged(
        _ recentFiles: [String: Date],
        readingsCountFrom: Date?,
        ownership: ClaudeCaptureOwnership,
        contents: (String) -> Data?,
        realPath: (String) -> String? = ClaudeCaptureOwnership.realPath
    ) -> [String: Date]? {
        if verdictOwnership != ownership {
            verdicts = [:]
            verdictOwnership = ownership
        }
        verdicts = verdicts.filter { recentFiles[$0.key] != nil }
        var counted: [String: Date] = [:]
        for (path, modified) in recentFiles {
            let verdict: Bool
            if let known = verdicts[path], known.modified == modified {
                verdict = known.counts
            } else {
                // Unreadable now: not counted this round, read again next time.
                guard let data = contents(path) else { verdicts[path] = nil; continue }
                verdict = ownership.counts(data: data, realPath: realPath)
                verdicts[path] = (modified, verdict)
            }
            if verdict { counted[path] = modified }
        }
        guard counted != lastDeliveredFiles
                || readingsCountFrom != lastDeliveredReadingsCountFrom else { return nil }
        lastDeliveredFiles = counted
        lastDeliveredReadingsCountFrom = readingsCountFrom
        return counted
    }
}
