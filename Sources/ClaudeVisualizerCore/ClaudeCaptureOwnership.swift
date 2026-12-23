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
/// carries Claude Code's `transcript_path`: the session's transcript,
/// `<home>/projects/<project folder>/<session>.jsonl`, where `<home>` is the
/// Claude folder the session runs with. That is the evidence used here,
/// decided before any merge or "newest" choice, by the transcript's own home
/// (compared for equality: Claude folders can be nested in one another):
///
/// - its home is the primary Claude folder: it counts;
/// - its home is another Claude folder visualizer knows (T3 Code's own, a
///   profile home): it never counts, even when that folder's `projects` links
///   back to the primary one, since it can be signed in to another account;
/// - its literal path is anywhere in T3 Code's own folder (`~/.t3`): never;
/// - otherwise the home's real path decides the same way, before any link
///   inside it is followed: the primary folder's counts (a linked `~/.claude`
///   keeps working); another known folder's, or one inside `~/.t3`'s real
///   path, never does, however it is spelled;
/// - otherwise it counts when the home of the transcript's real path is the
///   primary folder's real path;
/// - otherwise its home is a Claude folder visualizer does not know, nested
///   in the primary one or beside it: it counts only while visualizer knows
///   no other Claude folder, as in 1.5.38 (`~/.claude`, when it is not the
///   primary folder, is a known one). With a T3 Code or profile folder
///   known it does not count, on purpose: a separate config folder can be
///   signed in to another account, and 1.5.38 mixed them;
/// - a path of another shape belongs to the deepest known Claude folder that
///   holds it (the primary one on a tie), else is decided as above;
/// - a capture with no usable `transcript_path` counts only while visualizer
///   knows no other Claude folder, as before this rule.
///
/// The `~/.t3` exclusion comes before the unknown-folder rule: a T3 Code
/// folder visualizer does not list (or that is missing right now) never
/// counts.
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
    /// The real paths of `others` that are not the primary folder's.
    let othersReal: [String]
    /// The real paths of `excludedTrees`.
    let excludedTreesReal: [String]

    public init(primary: String, others: [String], excludedTrees: [String] = [],
                realPath: (String) -> String? = ClaudeCaptureOwnership.realPath) {
        let primary = Self.standardized(primary)
        self.primary = primary
        primaryReal = realPath(primary).map(Self.standardized)
        self.others = Array(Set(others.map(Self.standardized)).subtracting([primary])).sorted()
        self.excludedTrees = Array(Set(excludedTrees.map(Self.standardized))).sorted()
        othersReal = Array(Set(self.others.compactMap { realPath($0).map(Self.standardized) })
            .subtracting([primary, primaryReal].compactMap { $0 })).sorted()
        excludedTreesReal = Array(Set(self.excludedTrees.compactMap { realPath($0).map(Self.standardized) })).sorted()
    }

    /// The primary Claude folder and every other Claude folder of `registry`
    /// that is there (T3 Code's own, Hermes profile homes), plus Claude
    /// Code's default folder (`~/.claude`) when it is there and is not the
    /// primary one (chosen in Settings or through `CLAUDE_CONFIG_DIR`): it
    /// has its own sign-in, so it is a known other folder, never unknown.
    public init(registry: SourceRegistry, realPath: (String) -> String? = ClaudeCaptureOwnership.realPath) {
        let primary = registry.primary(.claude)
        let standard = registry.homeURL.appendingPathComponent(".claude").path
        let standardReal = realPath(standard)
        let standardIsOther = standardReal != nil && standardReal != realPath(primary.root.path)
            && Self.standardized(standard) != Self.standardized(primary.root.path)
        self.init(primary: primary.root.path,
                  others: registry.all(.claude).filter { $0.id != primary.id && $0.health != .missing }.map(\.root.path)
                      + (standardIsOther ? [standard] : []),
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
        if let home = Self.transcriptHome(literal) {
            if home == primary { return true }
            if others.contains(home) { return false }
            if excludedTrees.contains(where: { Self.isInside(literal, $0) }) { return false }
            if let verdict = realVerdict(home, realPath: realPath) { return verdict }
            if let primaryReal, Self.resolved(literal, realPath: realPath).flatMap(Self.transcriptHome) == primaryReal {
                return true
            }
            // A Claude folder visualizer does not know: as in 1.5.38 only
            // while it knows no other one (another may be another account).
            return others.isEmpty
        }
        // Another layout: the deepest known Claude folder that holds it.
        var holder: String?
        for folder in [primary] + others where Self.isInside(literal, folder) {
            if holder.map({ folder.count > $0.count }) ?? true { holder = folder }
        }
        if let holder { return holder == primary }
        if excludedTrees.contains(where: { Self.isInside(literal, $0) }) { return false }
        // The same by real path: the nearest folder above it that decides.
        var folder = URL(fileURLWithPath: literal).deletingLastPathComponent()
        while folder.path != "/", !folder.path.isEmpty {
            if let verdict = realVerdict(folder.path, realPath: realPath) { return verdict }
            folder.deleteLastPathComponent()
        }
        if let primaryReal, let real = Self.resolved(literal, realPath: realPath), Self.isInside(real, primaryReal) {
            return true
        }
        return others.isEmpty
    }

    /// What a folder's real path says: true for the primary Claude folder,
    /// false for another known one or a folder of T3 Code's, nil otherwise.
    private func realVerdict(_ folder: String, realPath: (String) -> String?) -> Bool? {
        guard let real = realPath(folder).map(Self.standardized) else { return nil }
        if real == primaryReal { return true }
        if othersReal.contains(real) || excludedTreesReal.contains(where: { Self.isInside(real, $0) }) { return false }
        return nil
    }

    /// The Claude folder of a transcript spelled
    /// `<home>/projects/<project folder>/<session>.jsonl`, or nil for a path
    /// of another shape.
    static func transcriptHome(_ path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[parts.count - 1].hasSuffix(".jsonl"),
              parts[parts.count - 3] == "projects" else { return nil }
        return "/" + parts.dropLast(3).joined(separator: "/")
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
