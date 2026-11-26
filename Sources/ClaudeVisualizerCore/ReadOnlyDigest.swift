import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public enum ReadOnlyBase64URL {

    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decodes only the canonical encoding: no padding characters, no standard
    /// base64 alphabet, no impossible length, no non-zero unused trailing bits.
    /// `expectedBytes` pins the width, which is what the signed fields require.
    public static func decode(_ text: String, expectedBytes: Int? = nil) -> Data? {
        guard !text.isEmpty else { return nil }
        guard !text.contains("="), !text.contains("+"), !text.contains("/") else { return nil }
        guard text.utf8.allSatisfy({ isAlphabetByte($0) }) else { return nil }
        let remainder = text.count % 4
        guard remainder != 1 else { return nil }

        var padded = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        if remainder > 0 { padded += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: padded) else { return nil }
        if let expected = expectedBytes, data.count != expected { return nil }
        // Round-trip rejects alternate spellings that decode to the same bytes.
        guard encode(data) == text else { return nil }
        return data
    }

    public static func isCanonical(_ text: String, expectedBytes: Int) -> Bool {
        decode(text, expectedBytes: expectedBytes) != nil
    }

    private static func isAlphabetByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "_"):
            return true
        default:
            return false
        }
    }
}

public enum ReadOnlyDigest {

    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func base64URLSHA256(_ data: Data) -> String {
        ReadOnlyBase64URL.encode(sha256(data))
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }


}
