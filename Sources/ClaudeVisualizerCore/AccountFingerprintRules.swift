import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Non-secret, stable identifiers proving that two machines observe the SAME
/// provider account.
///
/// Both Macs sign in to one Anthropic account and one ChatGPT account, so a
/// quota window is ONE resource observed twice — reconciled, never summed. The
/// merge is only safe when both snapshots prove they describe the same account,
/// and that proof has to travel over the wire without carrying an email address,
/// a token, or a raw account UUID. A truncated SHA-256 of the account's stable
/// identity does exactly that: identical inputs agree, different inputs do not,
/// and the digest reveals nothing about the account.
///
/// The digest shape (SHA-256, lowercase hex, first 20 characters) MUST stay
/// byte-identical to Hermes' own read-only account probe. The two are compared
/// directly, so a different length or casing here silently disables every
/// cross-machine merge rather than failing loudly.
public enum AccountFingerprintRules {
    public static let fingerprintLength = 20

    /// Bound on a JWT segment. Real identity tokens are a few KB; anything far
    /// larger is malformed input, not a credential worth decoding.
    private static let maximumJWTSegmentBytes = 64 * 1024

    public static func fingerprint(forStableIdentity identity: String?) -> String? {
        guard let identity = identity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !identity.isEmpty,
              let data = identity.data(using: .utf8) else { return nil }
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(fingerprintLength))
    }

    /// The ChatGPT account id is the account-level identity; `sub` is the
    /// per-user fallback for tokens that carry no account claim. Hermes picks
    /// the same order, so both sides derive the same digest from one login.
    public static func codexStableIdentity(
        chatGPTAccountID: String?,
        subject: String?
    ) -> String? {
        if let accountID = chatGPTAccountID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountID.isEmpty {
            return accountID
        }
        let subject = subject?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (subject?.isEmpty == false) ? subject : nil
    }

    /// Decodes a JWT's claims segment. This reads the payload only — it does not
    /// and must not verify the signature: the token is being used purely as a
    /// local record of which account this machine is logged in to, never as an
    /// authorization decision.
    public static func decodeJWTPayload(_ token: String?) -> Data? {
        guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        var segment = String(segments[1])
        guard !segment.isEmpty, segment.utf8.count <= maximumJWTSegmentBytes else { return nil }
        segment = segment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = segment.count % 4
        if remainder > 0 {
            segment += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: segment)
    }
}
