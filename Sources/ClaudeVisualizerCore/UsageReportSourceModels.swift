#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - Errors

public enum UsageReportSourceError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidScopeToken(String)
    case reportSourceUnavailable(String)

    public var description: String {
        switch self {
        case let .invalidScopeToken(token): return "report scope token '\(token)' is not a bounded opaque identifier"
        case let .reportSourceUnavailable(reason): return "no report source is available: \(reason)"
        }
    }
}

// MARK: - Scope

/// The local accumulation a manually built usage report covers.
public enum UsageReportScope: Sendable, Equatable, Hashable, Codable {
    case local(installation: String)

    /// Stable local scope identity for report documents.
    public var key: String {
        switch self {
        case let .local(installation): return "local:\(installation)"
        }
    }

    public var kind: String {
        switch self {
        case .local: return "local"
        }
    }

    /// The opaque installation token, already normalized.
    public var owner: String {
        switch self {
        case let .local(installation): return installation
        }
    }

    public var isValid: Bool { UsageReportScopeToken.isValid(owner) }

    /// Human label. It never carries a host name, an account or a path.
    public var displayName: String {
        switch self {
        case .local: return "This Mac"
        }
    }
}

/// Scope owners are bounded opaque tokens. The app derives them through
/// `token(from:)`, which digests whatever local identity it holds, so a host
/// name, account id or path never reaches a report scope or seal key.
public enum UsageReportScopeToken {
    public static let prefix = "inst-"
    public static let maximumLength = 64

    /// Characters that would make a token look like a path, a URL, a credential
    /// or a free-form label.
    static let forbidden = ["/", "\\", " ", "\t", "\n", ":", "~", "\0", "@", "?", "#"]

    public static func isValid(_ token: String) -> Bool {
        guard !token.isEmpty, token.count <= maximumLength else { return false }
        guard token.hasPrefix(prefix) else { return false }
        let body = token.dropFirst(prefix.count)
        guard !body.isEmpty, body.count <= maximumLength - prefix.count else { return false }
        for character in body where !(character.isASCII && (character.isNumber || ("a"..."f").contains(character))) {
            return false
        }
        for forbiddenToken in forbidden where token.contains(forbiddenToken) { return false }
        return true
    }

    /// The only way a scope owner is minted: a domain-separated digest, so the
    /// input identity never appears in a report document or seal key.
    public static func token(from identity: String) -> String {
        let digest = SHA256.hash(data: Data(("visualizer.report-scope.v1|" + identity).utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return prefix + String(hex.prefix(16))
    }
}
