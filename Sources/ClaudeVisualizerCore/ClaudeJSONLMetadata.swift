import Foundation

/// Metadata readers for Claude JSONL chunks that do not need parser state.
public enum ClaudeJSONLMetadata {
    /// Returns true when any complete JSONL entry in `text` carries exactly
    /// the requested cwd. Subdirectories deliberately do not match.
    public static func chunkContainsExactCwd(_ text: String, cwd: String) -> Bool {
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entryCwd = json["cwd"] as? String else {
                continue
            }
            if entryCwd == cwd {
                return true
            }
        }
        return false
    }
}
