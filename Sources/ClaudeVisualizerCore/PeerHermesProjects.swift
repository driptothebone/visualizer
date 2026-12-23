import Foundation

/// #219. A repository touched by a Hermes tool is evidence for an assigned
/// group. It never becomes a starting directory or another measurement.
enum PeerHermesProjects {
    /// Keyed by the two pseudonyms already carried by the matching usage.
    typealias Wire = [String: [String]]

    struct Session: Hashable, Sendable {
        let profile: String
        let child: String

        init(_ profile: String, _ child: String) {
            self.profile = profile
            self.child = child
        }

        init?(_ fact: UsageLedgerFact) {
            guard fact.harness == .hermes, fact.projectID == nil,
                  let profile = fact.profileID, let child = fact.childSessionID else { return nil }
            self.init(profile, child)
        }

        // The wire hashes the exact bytes of both values. Canonically
        // equivalent spellings must not admit a different session's names.
        static func == (left: Self, right: Self) -> Bool {
            left.profile.utf8.elementsEqual(right.profile.utf8) && left.child.utf8.elementsEqual(right.child.utf8)
        }

        var sourceKey: String {
            PeerUsageExchange.pseudonym("profile", profile) + "." + PeerUsageExchange.pseudonym("session", child)
        }
    }

    /// Only sessions with a shared profile can take a local group assignment.
    /// Discard a whole ambiguous list rather than increase another member's share.
    static func decoded(_ raw: Any, facts: [UsageLedgerFact], canonical: Bool) throws -> Wire {
        var kept: Wire = [:]
        if let wire = raw as? Wire, wire.count <= facts.count {
            var checked: [String: String] = [:]
            for fact in facts {
                guard let session = Session(fact), let name = fact.profileName else { continue }
                let key = session.profile + "." + session.child
                guard let names = wire[key], kept[key] == nil else { continue }
                // Most facts refer to the same few profiles. Validate each
                // spelling once, and only for a session with a split.
                if checked[session.profile]?.utf8.elementsEqual(name.utf8) != true {
                    guard PeerUsageNameGate.allowsLabel(name, key: "profileName"),
                          PeerUsageExchange.pseudonym("profile", name) == session.profile else { continue }
                    checked[session.profile] = name
                }
                if valid(names) { kept[key] = names }
            }
            if !kept.isEmpty && kept.count == wire.count { return kept }
        }
        if canonical { throw PeerUsageExchange.ExchangeError.malformed("not_canonical_hermes_projects") }
        return kept
    }

    static func valid(_ names: [String]) -> Bool {
        !names.isEmpty && names.count <= maximumPerSession &&
            names.allSatisfy { PeerUsageNameGate.allowsLabel($0, key: "projectName") } &&
            names == Set(names).sorted()
    }

    /// An oversized list leaves the session unallocated. Never present the
    /// first few repositories as though they were the entire set.
    static let maximumPerSession = 256

    /// After the receiver's usual filtering, map approved shared profiles
    /// and opaque session ids to its existing report attribution relation.
    static func metadata(_ wire: Wire, installation: String, facts: [UsageLedgerFact]) throws -> [String: String] {
        guard !wire.isEmpty else { return [:] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var values: [String: String] = [:]
        var profiles: [Data: String] = [:]
        for session in Set(facts.compactMap(Session.init)) {
            let bytes = Data(session.profile.utf8)
            let profile = profiles[bytes] ?? PeerUsageExchange.pseudonym("profile", session.profile)
            profiles[bytes] = profile
            let key = profile + "." + session.child
            guard let repositories = wire[key] else { continue }
            let record = UsageSessionAttribution(installationID: installation, profileID: session.profile, sessionID: session.child,
                                                 repositories: repositories, isSubagent: false, parentSessionID: nil, startedAtMs: nil)
            values[key] = String(decoding: try encoder.encode(record), as: UTF8.self)
        }
        return values
    }
}

extension UsageLedgerStore {
    /// Both the full encoder and the frozen-day encoder read the same
    /// metadata under the publication snapshot, only when names are on.
    func peerHermesProjects(installation: String, gate: PeerUsageNameGate?, sessions: Set<PeerHermesProjects.Session>) throws
        -> PeerHermesProjects.Wire {
        guard let gate, !sessions.isEmpty, !gate.projects.isEmpty else { return [:] }
        return try withStatement("""
            SELECT value FROM ledger_metadata
            WHERE key GLOB 'session_attribution.*'
              AND CASE WHEN json_valid(value)
                       THEN json_array_length(value, '$.repositories') > 0 AND json_extract(value, '$.installationID') = ?
                       ELSE 0 END
            ORDER BY key
            """) { statement in
            try bind(statement, 1, installation)
            let decoder = JSONDecoder()
            var wire: PeerHermesProjects.Wire = [:]
            while try stepRow(statement) {
                guard let value = columnText(statement, 0),
                      let evidence = try? decoder.decode(UsageSessionAttribution.self, from: Data(value.utf8)),
                      evidence.harness == nil || evidence.harness == UsageHarness.hermes.rawValue,
                      evidence.repositories.count <= PeerHermesProjects.maximumPerSession else { continue }
                let session = PeerHermesProjects.Session(evidence.profileID, evidence.sessionID)
                guard sessions.contains(session), gate.profile(session.profile, harness: .hermes) != nil else { continue }
                let approved = evidence.repositories.compactMap(gate.project)
                guard approved.count == evidence.repositories.count else { continue }
                wire[session.sourceKey] = Set(approved).sorted()
            }
            return wire
        }
    }

    /// Replace only this peer's group evidence. Removing names, a changed
    /// session, and an old sender all drop stale rows in the import transaction.
    func replacePeerHermesProjects(installation: String, values: [String: String]) throws {
        let prefix = "session_attribution.peer." + CLILedgerText.sha256Hex(installation) + "."
        let previous = Dictionary(uniqueKeysWithValues: try metadataValues(withPrefix: prefix, limit: nil))
        for key in previous.keys where values[key] == nil {
            try withStatement("DELETE FROM ledger_metadata WHERE key = ?") { statement in
                try bind(statement, 1, prefix + key)
                try stepToCompletion(statement)
            }
        }
        for (key, value) in values where previous[key] != value {
            try writeMetadata(key: prefix + key, value: value)
        }
    }
}
