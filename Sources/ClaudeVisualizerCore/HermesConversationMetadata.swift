import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Optional display scope, never job-owner authentication or an accounting key.
/// Older peers omit it; malformed blocks are discarded without losing a row.
public struct HermesConversationMetadata: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case conversation, unresolved, placeholder
    }
    public let profileID: String
    public let profileLabel: String
    public let kind: Kind
    /// Sender-assigned ordinal, never recomputed from a filtered/received subset.
    public let ordinal: Int?
    public let title: String?
    public var rowName: String { ordinal.map { "\(profileLabel) \($0)" } ?? profileLabel }

    public init?(profileID: String, profileLabel: String, kind: Kind, ordinal: Int? = nil, title: String? = nil) {
        let prefix = "hermes-profile-"
        let digest = profileID.dropFirst(prefix.count)
        guard profileID.hasPrefix(prefix), digest.count == 64,
              digest.allSatisfy({ "0123456789abcdef".contains($0) }),
              !profileLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profileLabel.utf8.count <= 256,
              !profileLabel.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        self.profileID = profileID
        self.profileLabel = profileLabel
        self.kind = kind
        self.ordinal = ordinal.flatMap { $0 > 0 ? $0 : nil }
        self.title = title.flatMap { DashboardSafeLabel.allows($0) ? $0 : nil }
    }

    public func forPeer(shareSessionNames: Bool) -> Self? {
        Self(profileID: profileID,
             profileLabel: shareSessionNames ? DashboardSafeLabel.label(profileLabel, dimension: "profile")
                : "Hermes profile #" + String(profileID.suffix(8)),
             kind: kind, ordinal: ordinal, title: shareSessionNames ? title : nil)
    }

    public static func make(machineID: String, profileName: String, profileLabel: String, kind: Kind, ordinal: Int? = nil, title: String? = nil) -> Self? {
        let canonical = "hermes-profile-v1:" + [machineID, profileName]
            .map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return Self(profileID: "hermes-profile-" + digest, profileLabel: profileLabel, kind: kind, ordinal: ordinal, title: title)
    }

    /// Validate only the canonical opaque display-key shape; never owner authentication.
    public static func validatedPresentationID(_ value: String) -> String? {
        let prefix = "hermes-conversation-"
        let digest = value.dropFirst(prefix.count)
        guard value.hasPrefix(prefix), digest.count == 64,
              digest.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return value
    }

    public func rowLabel(conversationID: String, title: String, multiple: Bool) -> String {
        // Older callers/peers have no ordinal; the profile is a safe fallback.
        rowName
    }

    /// Stable first-seen profile order; missing metadata never invents a group.
    public static func grouped<Row>(_ rows: [Row], metadata: (Row) -> Self?) -> [(metadata: Self?, rows: [Row])] {
        var result: [(metadata: Self?, rows: [Row])] = []
        var positions: [String: Int] = [:]
        for row in rows {
            let scope = metadata(row)
            if let scope, let index = positions[scope.profileID] {
                result[index].rows.append(row)
            } else {
                if let scope { positions[scope.profileID] = result.count }
                result.append((scope, [row]))
            }
        }
        return result
    }

    private enum CodingKeys: String, CodingKey { case profileID, profileLabel, kind, ordinal, title }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let profileID = try values.decode(String.self, forKey: .profileID)
        let profileLabel = try values.decode(String.self, forKey: .profileLabel)
        let kind = try values.decode(Kind.self, forKey: .kind)
        guard let valid = Self(profileID: profileID, profileLabel: profileLabel, kind: kind,
            ordinal: try? values.decodeIfPresent(Int.self, forKey: .ordinal),
            title: try? values.decodeIfPresent(String.self, forKey: .title)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Invalid Hermes presentation metadata"))
        }
        self = valid
    }
}
