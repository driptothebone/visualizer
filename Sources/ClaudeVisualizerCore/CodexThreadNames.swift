import Foundation

/// #206: the names Codex itself gave its sessions (`thread_name` in
/// `session_index.jsonl`), read again only when that file changed. A live
/// row shows it before its folder's name; nothing else of the file is kept.
public final class CodexThreadNames: @unchecked Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    private let lock = NSLock()
    private var files: [String: (size: Int, modified: Date, names: [String: String])] = [:]

    public init() {}

    /// `codexFolder` is the folder that holds `session_index.jsonl`.
    public func name(sessionID: String, codexFolder: String) -> String? {
        names(sessionIDs: [sessionID], codexFolder: codexFolder)[sessionID]
    }

    /// The names of `sessionIDs` in one Codex folder, with one `stat` of its
    /// index on a warm scan. A session without a usable name
    /// (`SessionFolderName.title`) is left out.
    public func names(sessionIDs: [String], codexFolder: String) -> [String: String] {
        guard !sessionIDs.isEmpty else { return [:] }
        let path = (codexFolder as NSString).appendingPathComponent("session_index.jsonl")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return [:] }
        lock.lock(); defer { lock.unlock() }
        let names: [String: String]
        if let known = files[path], known.size == size, known.modified == modified {
            names = known.names
        } else {
            var read: [String: String] = [:]
            for row in UsageSessionMetadata.objects(URL(fileURLWithPath: path), maximumBytes: Self.maximumBytes, tail: false) {
                if let id = row["id"] as? String,
                   let name = SessionFolderName.title(UsageSessionMetadata.cleanTitle(row["thread_name"])) { read[id] = name }
            }
            files[path] = (size, modified, read)
            names = read
        }
        return sessionIDs.reduce(into: [String: String]()) { result, id in
            if let name = names[id] { result[id] = name }
        }
    }
}
