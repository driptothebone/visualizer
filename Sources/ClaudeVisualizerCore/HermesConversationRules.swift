import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Display lineage only. Accounting keeps its existing per-source/profile keys.
public enum HermesConversationRules {
    public struct Group: Sendable {
        /// Nil means ancestry could not be proved. Never silently promote a
        /// truncated continuation to an independently identified root.
        public let rootID: String?
        public let current: HermesSessionRules.SessionRecord
        public let segmentIDs: Set<String>
        public let descendantIDs: Set<String>
        public var isResolved: Bool { rootID != nil }

        /// Stable across label changes, input order, continuation and restart.
        /// Domain-separated opaque keys avoid raw backend IDs in exports.
        public func presentationID(machineID: String) -> String {
            HermesConversationRules.presentationID(machineID: machineID, profileName: current.profileName,
                                                   rootID: rootID, segmentID: current.id)
        }
    }

    public static func presentationID(machineID: String, profileName: String, rootID: String?, segmentID: String) -> String {
        let parts = [machineID, profileName, rootID == nil ? "unresolved" : "root", rootID ?? segmentID]
        let canonical = "hermes-conversation-v1:" + parts.map { "\($0.utf8.count):\($0)" }.joined()
        return "hermes-conversation-" + SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func isHuman(_ record: HermesSessionRules.SessionRecord) -> Bool {
        !record.countsAsDelegation && !HermesSessionRules.isSubagentSource(record.source)
            && record.source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "cron"
    }

    /// #150: answered from `HermesLineageMemo` when this exact array was
    /// resolved before (an unchanged database hands every scan the same one).
    public static func resolve(profileName: String, records: [HermesSessionRules.SessionRecord]) -> [Group] {
        HermesLineageMemo.shared.lineage(for: records).groups(profileName: profileName)
    }

    static func resolveUncached(profileName: String, records: [HermesSessionRules.SessionRecord]) -> [Group] {
        SettledWork.shared.add(.lineageResolves)
        let scoped = records.filter { $0.profileName == profileName }
        let buckets = Dictionary(grouping: scoped, by: \.id)
        // A duplicate ID must not pick whichever conflicting row happened to
        // arrive first. Real SQLite IDs are unique; malformed input is not.
        let byID = buckets.compactMapValues { $0.count == 1 ? $0[0] : nil }
        func root(of id: String) -> String? {
            var cursor = id
            var visited: Set<String> = []
            for _ in 0..<128 {
                guard visited.insert(cursor).inserted, let record = byID[cursor],
                      !cursor.isEmpty, cursor.utf8.count <= 256,
                      !cursor.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
                if let parentID = record.parentSessionID {
                    guard let parent = byID[parentID] else { return nil }
                    if isHuman(record), parent.endReason == "session_reset" { return record.id }
                    // Human continuations cannot run backwards through a
                    // delegated record and become its parent conversation.
                    guard !isHuman(record) || isHuman(parent) else { return nil }
                    cursor = parentID
                } else {
                    return isHuman(record) ? cursor : nil
                }
            }
            return nil
        }
        var segments: [String: [HermesSessionRules.SessionRecord]] = [:]
        var unresolved: [Group] = []
        for record in scoped where isHuman(record) {
            guard let rootID = root(of: record.id) else {
                // Only unique rows can be surfaced. Conflicting duplicates
                // have no authoritative current measurement to render.
                if byID[record.id] != nil {
                    unresolved.append(Group(rootID: nil, current: record, segmentIDs: [record.id], descendantIDs: []))
                }
                continue
            }
            segments[rootID, default: []].append(record)
        }
        var descendantsByRoot: [String: Set<String>] = [:]
        for record in scoped where record.countsAsDelegation {
            if let rootID = root(of: record.id) {
                descendantsByRoot[rootID, default: []].insert(record.id)
            }
        }
        var groups = segments.map { rootID, members in
            let current = members.max {
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.id < $1.id
            }!
            return Group(rootID: rootID, current: current, segmentIDs: Set(members.map(\.id)),
                         descendantIDs: descendantsByRoot[rootID] ?? [])
        }
        groups.append(contentsOf: unresolved)
        return groups.sorted { ($0.rootID ?? $0.current.id) < ($1.rootID ?? $1.current.id) }
    }
}
