import Foundation

/// #194: the Claude `sessions` files one scan reads: the primary folder's,
/// then those of T3 Code's own Claude folders. The full scan and the
/// one-second pass list the same folders and merge them with this one rule,
/// so a session started in a T3 Code folder is registered on the next pass
/// of either, never shown first as an unregistered process.
public enum ClaudeSessionListing {
    public struct Listing: Equatable, Sendable {
        /// Every file name, the primary folder's first.
        public var files: [String]
        /// For the files whose record is read from one of T3 Code's
        /// folders (not in the primary folder, or newer there): that folder.
        public var fileHomes: [String: String]

        public init(files: [String], fileHomes: [String: String]) {
            self.files = files
            self.fileHomes = fileHomes
        }
    }

    /// - Parameters:
    ///   - primary: the primary `sessions` listing; nil when it could not be
    ///     listed.
    ///   - primaryIsMissing: whether that folder is verified not to exist
    ///     (asked only when `primary` is nil and there are other folders).
    ///   - additional: each T3 Code Claude folder with its `sessions`
    ///     listing; nil when that one could not be listed.
    ///   - startedAt: the `startedAt` of the usable record of one file in
    ///     one folder (nil home: the primary folder), or nil when none can be
    ///     read. Asked only for a name listed in more than one folder, so a
    ///     pass without such a name reads no record here.
    /// - Returns: nil when the primary folder cannot be read, as before.
    ///   Without other folders a missing primary folder is nil too, exactly
    ///   as before; with them it is empty (Claude Code used only through T3
    ///   Code). A folder that cannot be listed is left out on its own. A
    ///   name is listed once. When it is in more than one folder (a record
    ///   Claude left behind, its pid since reused by a session in another
    ///   folder), the record that started last wins: a pid belongs to the
    ///   last process started with it. On a tie, or when no start can be
    ///   read, the folder listed first (the primary one) wins, as before.
    public static func merge(primary: [String]?, primaryIsMissing: () -> Bool,
                             additional: [(home: String, files: [String]?)],
                             startedAt: (_ home: String?, _ file: String) -> Date? = { _, _ in nil }) -> Listing? {
        var files: [String]
        if let primary {
            files = primary
        } else if !additional.isEmpty, primaryIsMissing() {
            files = []
        } else {
            return nil
        }
        // Every folder a name is listed in, in listing order.
        var homes: [String: [String?]] = Dictionary(uniqueKeysWithValues: Set(files).map { ($0, [nil]) })
        for (home, extra) in additional {
            for file in (extra ?? []).sorted() where file.hasSuffix(".json") {
                if homes[file] == nil {
                    files.append(file)
                    homes[file] = [home]
                } else if !homes[file]!.contains(home) {
                    homes[file]!.append(home)
                }
            }
        }
        var fileHomes: [String: String] = [:]
        for (file, candidates) in homes {
            var winner = candidates[0]
            if candidates.count > 1 {
                var latest: Date?
                for home in candidates {
                    guard let start = startedAt(home, file) else { continue }
                    if latest.map({ start > $0 }) ?? true {
                        latest = start
                        winner = home
                    }
                }
            }
            if let winner { fileHomes[file] = winner }
        }
        return Listing(files: files, fileHomes: fileHomes)
    }
}

/// #194: the last good record of each session file whose name is listed in
/// more than one Claude folder, by the file's path, as either scan last read
/// it. A record caught mid-rewrite right after then falls back to its own
/// file's record, never to another folder's file of the same name.
/// - Only complete reads are kept, and only while the name still collides
///   (`keep(only:)`); a removed or unusable file is forgotten.
/// - Like `ClaudeSessionRecordRules.usableRecord`, a kept record stands in
///   only while its process lives, and one whose process ended is forgotten.
/// - It is not the full scan's cache: nothing here is a size/date shortcut.
public struct ClaudeSessionCollisionRecords<Record> {
    private var records: [String: Record] = [:]

    public init() {}

    /// The kept record of `path`, if any.
    public func lastGood(_ path: String) -> Record? { records[path] }

    /// The paths with a kept record.
    public var paths: Set<String> { Set(records.keys) }

    /// The usable record of `path` for this read: the read itself when
    /// complete (and kept), else the kept record of the same path, else
    /// `fallback` (the full scan's record of that same file), while its
    /// process lives.
    public mutating func usableRecord(path: String, read: ClaudeSessionRecordRead<Record>, fallback: Record?,
                                      isAlive: (Record) -> Bool) -> Record? {
        if case .record(let record) = read {
            records[path] = record
            return record
        }
        let usable = ClaudeSessionRecordRules.usableRecord(read, lastGood: records[path] ?? fallback, isAlive: isAlive)
        if usable == nil { records[path] = nil }
        return usable
    }

    /// Another complete read of a kept path (the other scan's), kept in its
    /// place; a path not kept is left alone.
    public mutating func update(_ path: String, with record: Record) {
        if records[path] != nil { records[path] = record }
    }

    /// Forgets every path not in `paths` (the files of names that still
    /// collide).
    public mutating func keep(only paths: Set<String>) {
        records = records.filter { paths.contains($0.key) }
    }
}
