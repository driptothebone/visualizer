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
        /// For the files that are not in the primary folder: the Claude
        /// folder they were listed in.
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
    /// - Returns: nil when the primary folder cannot be read, as before.
    ///   Without other folders a missing primary folder is nil too, exactly
    ///   as before; with them it is empty (Claude Code used only through T3
    ///   Code). A folder that cannot be listed is left out on its own; a
    ///   name listed already is not listed twice.
    public static func merge(primary: [String]?, primaryIsMissing: () -> Bool,
                             additional: [(home: String, files: [String]?)]) -> Listing? {
        var files: [String]
        if let primary {
            files = primary
        } else if !additional.isEmpty, primaryIsMissing() {
            files = []
        } else {
            return nil
        }
        var fileHomes: [String: String] = [:]
        var listed = Set(files)
        for (home, extra) in additional {
            for file in (extra ?? []).sorted() where file.hasSuffix(".json") && listed.insert(file).inserted {
                files.append(file)
                fileHomes[file] = home
            }
        }
        return Listing(files: files, fileHomes: fileHomes)
    }
}
