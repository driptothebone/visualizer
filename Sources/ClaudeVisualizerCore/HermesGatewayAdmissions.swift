import Foundation

/// Read-only projection of the stock Hermes gateway's durable dispatch state.
/// An admission is not an approval: no prompt, payload, request ID, or log is read.
public enum HermesGatewayAdmissions {
    /// The admission and the profile's current epoch come from one SQLite
    /// statement. They are only candidates until matched to a live owner.
    public struct Candidate: Decodable, Hashable, Sendable {
        let id: String
        let epoch: Int64
        let instanceID: String
        let generation: Int64
    }

    /// A profile-wide stamp is a reason to re-read, not a negative admission
    /// result. The SELECT joins the admission, generation and epoch in one
    /// SQLite snapshot; another WAL commit need not invalidate that snapshot.
    public struct Source {
        private let generation: String
        private let database: URL
        private let mainFile: SourceFileStamp.FileIdentity

        public init?(database: URL) {
            guard let mainFile = SourceFileStamp.fileIdentity(database),
                  let generation = SourceFileStamp.databaseGeneration(database) else { return nil }
            self.database = database
            self.mainFile = mainFile
            self.generation = generation
        }

        public func revalidate(_ candidates: Set<Candidate>,
                               read: () -> Set<Candidate>?) -> Set<Candidate> {
            let currentGeneration = SourceFileStamp.databaseGeneration(database)
            guard SourceFileStamp.fileIdentity(database) == mainFile else { return [] }
            if currentGeneration == generation { return candidates }
            let current = read()
            guard SourceFileStamp.fileIdentity(database) == mainFile else { return [] }
            // A failed re-read of the same store is not settlement. The
            // caller still has to prove the original admission's live owner.
            return current ?? candidates
        }
    }

    /// A missing table or column is normal for old or partly upgraded stores.
    /// Nil is a failed optional read, not a reason to drop the base records.
    public static func candidates(for records: [HermesSessionRules.SessionRecord],
                                  query: (String) -> Data?) -> Set<Candidate>? {
        guard !records.isEmpty else { return [] }
        struct Schema: Decodable { let supported: Int }
        let schemaSQL = """
            SELECT (
                (SELECT COUNT(*) FROM main.sqlite_master
                  WHERE type='table' AND name IN ('session_admissions','runtime_epoch','sessions'))=3
                AND (SELECT COUNT(*) FROM pragma_table_info('session_admissions','main')
                      WHERE name IN ('target_session_id','status','owner_epoch','generation'))=4
                AND (SELECT COUNT(*) FROM pragma_table_info('runtime_epoch','main')
                      WHERE name IN ('singleton','epoch','instance_id'))=3
                AND (SELECT COUNT(*) FROM pragma_table_info('sessions','main')
                      WHERE name IN ('id','runtime_generation'))=2
            ) AS supported;
            """
        let decoder = JSONDecoder()
        guard let schema = query(schemaSQL),
              let supported = (try? decoder.decode([Schema].self, from: schema))?.first?.supported else { return nil }
        guard supported == 1 else { return [] }
        // Target/status is a stock index. Restrict the query to the bounded
        // display set and its loaded ancestors, not the entire admission history.
        let ids = HermesSessionReadCursor.sqlList(Set(records.map(\.id)))
        let sql = """
            SELECT DISTINCT a.target_session_id AS id, e.epoch, e.instance_id AS instanceID, a.generation
              FROM session_admissions a
              JOIN runtime_epoch e ON e.singleton=1 AND e.epoch=a.owner_epoch AND e.epoch>0
              JOIN sessions s ON s.id=a.target_session_id AND s.runtime_generation=a.generation
             WHERE a.target_session_id IN (\(ids)) AND a.status='started'
             LIMIT 4097;
            """
        guard let data = query(sql), let started = try? decoder.decode([Candidate].self, from: data),
              started.count <= 4096 else { return nil }
        return Set(started)
    }

    public static func owned(_ candidates: Set<Candidate>, by owner: HermesGatewayOwner?,
                             profileHome: URL) -> Set<Candidate> {
        guard let owner else { return [] }
        return candidates.filter { owner.owns(profileHome: profileHome, instanceID: $0.instanceID, epoch: $0.epoch) }
    }

    public static func filling(_ records: [HermesSessionRules.SessionRecord],
                               owned: Set<Candidate>) -> [HermesSessionRules.SessionRecord] {
        guard !owned.isEmpty else { return records }
        let active = Set(owned.map(\.id))
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return records.map { original in
            var record = original
            record.gatewayTurnAdmitted = false
            guard record.endedAt == nil, !record.countsAsDelegation else { return record }
            var cursor = original
            var visited: Set<String> = [cursor.id]
            // A compression continuation is still owned by the admission on
            // its logical root. Branch, reset and delegation edges aren't.
            for _ in 0..<128 {
                if active.contains(cursor.id) {
                    record.gatewayTurnAdmitted = true
                    break
                }
                guard !cursor.isTurnLeaseBoundary, let parentID = cursor.parentSessionID,
                      let parent = byID[parentID], parent.endReason == "compression",
                      parent.profileName == original.profileName, !parent.countsAsDelegation,
                      visited.insert(parentID).inserted else { break }
                cursor = parent
            }
            return record
        }
    }
}
