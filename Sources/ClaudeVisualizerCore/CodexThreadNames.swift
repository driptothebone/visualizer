import Foundation

/// #206: the names Codex itself gave its sessions (`thread_name` in
/// `session_index.jsonl`), read again only when that file changed. Used for a
/// live row whose folder is no name; nothing else of the file is kept.
public final class CodexThreadNames: @unchecked Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    private let lock = NSLock()
    private var files: [String: (size: Int, modified: Date, names: [String: String])] = [:]

    public init() {}

    /// `codexFolder` is the folder that holds `session_index.jsonl`.
    public func name(sessionID: String, codexFolder: String) -> String? {
        let path = (codexFolder as NSString).appendingPathComponent("session_index.jsonl")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let known = files[path], known.size == size, known.modified == modified { return known.names[sessionID] }
        var names: [String: String] = [:]
        for row in UsageSessionMetadata.objects(URL(fileURLWithPath: path), maximumBytes: Self.maximumBytes, tail: false) {
            if let id = row["id"] as? String, let name = UsageSessionMetadata.cleanTitle(row["thread_name"]) { names[id] = name }
        }
        files[path] = (size, modified, names)
        return names[sessionID]
    }
}
