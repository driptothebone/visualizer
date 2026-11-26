import Foundation

public enum ReadOnlyPrivacyRules {

    /// Whole words (after camelCase splitting) that may never appear as a leaf.
    /// Matching is word-exact, never a substring: `inputTokens` contains
    /// `tokens`, not `token`, and must stay allowed.
    public static let forbiddenWords: Set<String> = [
        "id", "ids", "uuid", "guid",
        "name", "names", "title",
        "path", "paths", "dir", "directory", "cwd",
        "command", "commands", "pid", "pids", "process",
        "prompt", "prompts", "transcript", "transcripts",
        "message", "messages", "content", "text",
        "token", "secret", "secrets", "password", "passwd",
        "credential", "credentials", "apikey", "jwt", "bearer", "cookie", "oauth",
        "database", "hostname", "machinename", "env", "environment",
        "raw", "log", "logs", "stderr", "stdout", "rollout", "conversation", "thread",
    ]

    /// A single string value larger than this is prose, a prompt or a
    /// transcript rather than an aggregate label.
    public static let maximumStringValueBytes = 256

    /// Splits a camelCase / snake_case / kebab-case field name into lowercase
    /// words.
    public static func words(ofField name: String) -> [String] {
        var words: [String] = []
        var current = ""
        for character in name {
            if character == "_" || character == "-" || character == "." {
                if !current.isEmpty { words.append(current.lowercased()); current = "" }
                continue
            }
            if character.isUppercase {
                if !current.isEmpty { words.append(current.lowercased()) }
                current = String(character)
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }


    public static let summaryForbiddenWords: Set<String> = [
        "nodeid", "keyid", "secret", "token", "password", "credential", "apikey",
        "path", "prompt", "transcript", "profile", "username", "host", "address",
        "sessionid", "fingerprint", "pid", "nonce", "signature", "privatekey",
    ]

    public static let forbiddenValueFragments: [String] = [
        "/Users/", "/var/", "/private/", "/tmp/", "/home/", ".claude", ".hermes",
        "file://", "Bearer ", "sk-", "BEGIN PRIVATE KEY",
    ]


    public static func isUuidShaped(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        let widths = [8, 4, 4, 4, 12]
        guard parts.count == widths.count else { return false }
        for (part, width) in zip(parts, widths) {
            guard part.count == width, part.allSatisfy({ $0.isHexDigit }) else { return false }
        }
        return true
    }

    public static func looksLikeRawIdentifier(_ text: String) -> Bool {
        if ReadOnlyBase64URL.isCanonical(text, expectedBytes: 32) { return true }
        // A digest in hex, 32+ characters, is a raw correlator too.
        if text.count >= 32, text.allSatisfy({ $0.isHexDigit }) { return true }
        // A canonical UUID is a raw session/user/chat key shape.
        if ReadOnlyPrivacyRules.isUuidShaped(text) { return true }
        return false
    }

}
