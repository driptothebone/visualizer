import Foundation
import SQLite3

/// A bounded protobuf field reader for Antigravity's conversation blobs
/// (issue #12). Only varint and length-delimited fields are kept, and only the
/// field numbers asked for; an unknown wire type, a truncated field or a
/// field number 0 makes the whole blob unreadable (fail closed). Nothing a
/// blob carries besides numbers and the model name ever leaves this file.
enum AntigravityProtobuf {
    enum Value: Equatable, Sendable {
        case varint(UInt64)
        case bytes([UInt8])
    }

    struct DecodeError: Error, Equatable {}

    /// Fields by number, in order. Fixed-width fields (wire 1 and 5) are
    /// skipped; groups (3, 4) and unknown wire types are refused.
    static func fields(_ bytes: ArraySlice<UInt8>, wanted: Set<Int>) throws -> [Int: [Value]] {
        var result: [Int: [Value]] = [:]
        var index = bytes.startIndex
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard index < bytes.endIndex, shift < 64 else { throw DecodeError() }
                let byte = bytes[index]
                index += 1
                if shift == 63, byte > 1 { throw DecodeError() }
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
        }
        while index < bytes.endIndex {
            let tag = try varint()
            let number = tag >> 3
            guard number > 0, number < 1 << 29 else { throw DecodeError() }
            let field = Int(number)
            guard (result[field]?.count ?? 0) < 1024 else { throw DecodeError() }
            switch tag & 7 {
            case 0:
                let value = try varint()
                if wanted.contains(field) { result[field, default: []].append(.varint(value)) }
            case 1, 5:
                guard !wanted.contains(field) else { throw DecodeError() }
                let width = tag & 7 == 1 ? 8 : 4
                guard bytes.endIndex - index >= width else { throw DecodeError() }
                index += width
            case 2:
                let length = try varint()
                guard length <= UInt64(bytes.endIndex - index) else { throw DecodeError() }
                let end = index + Int(length)
                if wanted.contains(field) { result[field, default: []].append(.bytes(Array(bytes[index..<end]))) }
                index = end
            default:
                throw DecodeError()
            }
        }
        return result
    }

    // The numeric fields except timestamp seconds are bounded to 32 bits.
    // This also leaves room to add every token component without overflow.
    static func validate(_ fields: [Int: [Value]], numbers: Set<Int> = [], repeated: Set<Int> = [],
                         seconds: Bool = false) throws {
        for (key, values) in fields {
            guard values.count == 1 || repeated.contains(key) else { throw DecodeError() }
            for value in values {
                switch value {
                case .varint(let n):
                    let limit = seconds && key == 1 ? 99_999_999_999 : UInt64(UInt32.max)
                    guard numbers.contains(key), n <= limit else { throw DecodeError() }
                case .bytes:
                    guard !numbers.contains(key) else { throw DecodeError() }
                }
            }
        }
    }

    static func number(_ fields: [Int: [Value]], _ key: Int) -> Int64 {
        guard case .varint(let value)? = fields[key]?.first else { return 0 }
        return Int64(value)
    }

    static func bytes(_ fields: [Int: [Value]], _ key: Int) -> [UInt8]? {
        guard case .bytes(let value)? = fields[key]?.first else { return nil }
        return value
    }

    static func text(_ fields: [Int: [Value]], _ key: Int) -> String? {
        guard let value = bytes(fields, key), let text = String(bytes: value, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func nested(_ fields: [Int: [Value]], _ key: Int, wanted: Set<Int>) throws -> [Int: [Value]] {
        guard let value = bytes(fields, key) else { return [:] }
        return try Self.fields(value[...], wanted: wanted)
    }
}

/// One model call Antigravity recorded in a conversation database.
struct AntigravityUsageRecord: Equatable, Sendable {
    /// Response keys in preference order, or the row and retry index.
    let keys: [String]
    /// The name the same file recorded for the call, normalized; nil when it
    /// recorded none (never looked up from a compiled enum table).
    let model: String?
    let timestampMs: Int64?
    let inputTokens: Int64
    let cacheReadTokens: Int64
    let cacheWriteTokens: Int64
    let outputTokens: Int64
    let reasoningTokens: Int64

    var totalTokens: Int64 { inputTokens + cacheReadTokens + cacheWriteTokens + outputTokens }

    /// Resolve response aliases together across all files for a UUID.
    /// Model-id lookups, in contrast, have already happened per file.
    static func reconcile(_ candidates: [(String, Self)]) -> [(String, Self)] {
        // Union by shared response id; the lowest index owns the group.
        var parent = Array(candidates.indices)
        func root(_ index: Int) -> Int {
            var node = index
            while parent[node] != node { parent[node] = parent[parent[node]]; node = parent[node] }
            return node
        }
        var owner: [String: Int] = [:]
        for (index, candidate) in candidates.enumerated() {
            for id in candidate.1.keys {
                if let other = owner[id] {
                    let (a, b) = (root(index), root(other))
                    if a != b { parent[max(a, b)] = min(a, b) }
                } else {
                    owner[id] = index
                }
            }
        }
        var groups: [Int: [Self]] = [:]
        for index in candidates.indices { groups[root(index), default: []].append(candidates[index].1) }
        return groups.keys.sorted().compactMap { index in
            groups[index].map { (candidates[index].0, merged($0)) }
        }
    }

    /// Generation, step and file copies of one response can be at different
    /// stages of completion. Conflicting names never establish a price.
    private static func merged(_ members: [Self]) -> Self {
        let head = members[0]
        guard members.count > 1 else { return head }
        let names = Set(members.compactMap(\.model))
        var seen = Set<String>()
        let keys = members.flatMap(\.keys).filter { seen.insert($0).inserted }
        return Self(keys: keys, model: names.count == 1 ? names.first : nil,
                    timestampMs: members.compactMap(\.timestampMs).min(),
                    inputTokens: members.map(\.inputTokens).max() ?? 0,
                    cacheReadTokens: members.map(\.cacheReadTokens).max() ?? 0,
                    cacheWriteTokens: members.map(\.cacheWriteTokens).max() ?? 0,
                    outputTokens: members.map(\.outputTokens).max() ?? 0,
                    reasoningTokens: members.map(\.reasoningTokens).max() ?? 0)
    }
}

/// One `conversations/<id>.db` file, read without changing it.
struct AntigravityConversation: Equatable, Sendable {
    let id: String
    let records: [AntigravityUsageRecord]
}

/// Reads one Antigravity conversation database (`agy`, standalone or under
/// T3 Code's Antigravity profile). The layout comes from T3 Code's open
/// source reader and synthetic fixtures; agy publishes no schema, so every
/// rule here fails closed:
/// - only generation and step metadata and the trajectory identity are
///   selected. No step payloads, prompts, settings or credentials.
/// - a missing required table or column, an unknown wire type, an oversized
///   blob or a session id that does not match the file name makes the whole
///   file `unreadable` (its usage is unknown), never partly counted;
/// - the file is opened read-only with `query_only`, never creates `-wal` or
///   `-shm`, and is read immutably only when no WAL or journal exists, with
///   its stamp checked before and after.
enum AntigravityConversationReader {
    enum Outcome: Equatable, Sendable {
        case conversation(AntigravityConversation)
        /// A database without conversation tables (agy's summary index).
        case notConversation
        /// Could not be read safely or decoded; usage stays unknown.
        case unreadable
    }

    /// One blob larger than this is refused (T3 pages multi-MB rows).
    static let maximumBlobBytes = 32 * 1024 * 1024
    /// Rows read per file before the file counts as unreadable.
    static let maximumRows = 200_000

    static func read(fileURL: URL) -> Outcome {
        let path = fileURL.path
        guard let id = conversationID(fileName: fileURL.lastPathComponent) else { return .unreadable }
        let before = T3ThreadTitles.Generation(path)
        guard case .regular = before.database, before.journal == .absent else { return .unreadable }
        let db: OpaquePointer?
        switch SQLiteInPlaceRead.layout(path) {
        case .unsafe: return .unreadable
        case .walWithoutSidecars:
            guard before.permitsImmutableRead else { return .unreadable }
            db = SQLiteInPlaceRead.openImmutable(path)
        case .rollbackJournal, .walWithSidecars:
            db = SQLiteInPlaceRead.open(path)
        }
        guard let db else { return .unreadable }
        let result = read(db, id: id)
        // Discard a moving generation, including a replaced or newly
        // committed WAL. No immutable fallback on a live writer.
        return before == T3ThreadTitles.Generation(path) ? result : .unreadable
    }

    /// The conversation id is the file's own name: a UUID, lowercase.
    static func conversationID(fileName: String) -> String? {
        guard fileName.hasSuffix(".db") else { return nil }
        let stem = String(fileName.dropLast(3))
        guard stem.utf8.count == 36, let uuid = UUID(uuidString: stem) else { return nil }
        return uuid.uuidString.lowercased()
    }

    private static func read(_ db: OpaquePointer, id: String) -> Outcome {
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(maximumBlobBytes + 1024))
        let deadline = ReadOnlySQLiteQuery.Deadline()
        sqlite3_progress_handler(db, 1000, { context in
            guard let context else { return 1 }
            return Unmanaged<ReadOnlySQLiteQuery.Deadline>.fromOpaque(context).takeUnretainedValue().expired ? 1 : 0
        }, Unmanaged.passUnretained(deadline).toOpaque())
        defer {
            sqlite3_progress_handler(db, 0, nil, nil)
            withExtendedLifetime(deadline) {}
        }
        let settings = "PRAGMA query_only=1; PRAGMA trusted_schema=OFF; PRAGMA mmap_size=0; PRAGMA temp_store=MEMORY"
        guard sqlite3_exec(db, settings, nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else { return .unreadable }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        guard let tables = columns(db) else { return .unreadable }
        let hasGenerations = tables["gen_metadata"] != nil, hasSteps = tables["steps"] != nil
        guard hasGenerations || hasSteps else { return .notConversation }
        if hasGenerations, tables["gen_metadata"]?.isSuperset(of: ["idx", "data"]) != true { return .unreadable }
        if hasSteps, tables["steps"]?.isSuperset(of: ["idx", "metadata"]) != true { return .unreadable }
        do {
            guard try matchesIdentity(db, tables: tables, id: id) else { return .unreadable }
            var budget = DecodeBudget()
            let generations = hasGenerations
                ? try metadataRows(db, sql: "SELECT idx, data FROM gen_metadata ORDER BY idx", step: false,
                                   budget: &budget, deadline: deadline) : []
            let steps = hasSteps
                ? try metadataRows(db, sql: "SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx",
                                   step: true, budget: &budget, deadline: deadline) : []
            return .conversation(AntigravityConversation(id: id, records: records(generations: generations, steps: steps)))
        } catch {
            return .unreadable
        }
    }

    private static func matchesIdentity(_ db: OpaquePointer, tables: [String: Set<String>], id: String) throws -> Bool {
        if let meta = tables["trajectory_meta"] {
            let keys = ["trajectory_id", "cascade_id"].filter(meta.contains)
            guard !keys.isEmpty,
                  let rows = textRows(db, sql: "SELECT " + keys.joined(separator: ", ") + " FROM trajectory_meta LIMIT 17",
                                      columns: keys.count), rows.count <= 16 else { return false }
            let named = rows.map { $0.compactMap { $0?.lowercased() }.filter { !$0.isEmpty } }.filter { !$0.isEmpty }
            if !named.isEmpty { return named.allSatisfy { $0.contains(id) } }
        }
        // Older layouts put the session UUID in trajectory field 6. Never
        // inspect workspace URIs or other fields to derive an identity.
        guard tables["trajectory_metadata_blob"]?.contains("data") == true else { return false }
        var statement: OpaquePointer?
        let sql = "SELECT data FROM trajectory_metadata_blob LIMIT 2"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_BLOB,
              let data = sqlite3_column_blob(statement, 0) else { return false }
        let size = Int(sqlite3_column_bytes(statement, 0))
        guard size <= maximumBlobBytes else { return false }
        let fields = try AntigravityProtobuf.fields(Array(UnsafeRawBufferPointer(start: data, count: size))[...], wanted: [6])
        try AntigravityProtobuf.validate(fields)
        return AntigravityProtobuf.text(fields, 6)?.lowercased() == id && sqlite3_step(statement) == SQLITE_DONE
    }

    // MARK: Decoding (field numbers from T3 Code's reader)

    private static let rootFields: Set<Int> = [1]
    private static let generationFields: Set<Int> = [3, 4, 9, 17, 19, 21]
    private static let stepFields: Set<Int> = [1, 8, 9, 24, 28]
    private static let stepModelFields: Set<Int> = [1, 8, 12]
    private static let usageFields: Set<Int> = [1, 2, 3, 4, 5, 7, 9, 10, 11, 12]
    private static let retryFields: Set<Int> = [2]
    private static let timeWrapperFields: Set<Int> = [4]
    private static let timestampFields: Set<Int> = [1, 2]

    struct Metadata {
        let index: Int64
        /// The name this entry recorded (normalized), if any.
        let model: String?
        /// The numeric model id the entry recorded for its own call (its
        /// model block, else its primary usage), 0 when none. Only ever
        /// compared with other ids in the same file, never looked up.
        let modelID: Int64
        let timestampMs: Int64?
        let usages: [[Int: [AntigravityProtobuf.Value]]]
    }

    static func metadata(_ blob: [UInt8], index: Int64, step: Bool) throws -> Metadata {
        typealias P = AntigravityProtobuf
        let root = try P.fields(blob[...], wanted: step ? stepFields : rootFields)
        try P.validate(root, repeated: step ? [28] : [])
        if !step, P.bytes(root, 1) == nil { throw P.DecodeError() }
        let data = step ? root : try P.nested(root, 1, wanted: generationFields)
        let model = step ? try P.nested(data, 24, wanted: stepModelFields) : data
        if step { try P.validate(model, numbers: [1]) }
        else { try P.validate(data, numbers: [3], repeated: [17]) }
        var usages: [[Int: [P.Value]]] = []
        if let usage = P.bytes(data, step ? 9 : 4) { usages.append(try P.fields(usage[...], wanted: usageFields)) }
        let hasPrimary = !usages.isEmpty
        for case .bytes(let retry) in data[step ? 28 : 17] ?? [] {
            let wrapper = try P.fields(retry[...], wanted: retryFields)
            try P.validate(wrapper)
            if let usage = P.bytes(wrapper, 2) { usages.append(try P.fields(usage[...], wanted: usageFields)) }
        }
        for usage in usages {
            try P.validate(usage, numbers: [1, 2, 3, 4, 5, 9, 10])
            for key in [7, 11, 12] {
                if let bytes = P.bytes(usage, key) {
                    guard bytes.count <= 1024, String(bytes: bytes, encoding: .utf8) != nil else { throw P.DecodeError() }
                }
            }
        }
        let primaryModelID = hasPrimary ? P.number(usages[0], 1) : 0
        let modelKeys = step ? [12, 8] : [19, 21]
        for key in modelKeys {
            if let name = P.bytes(model, key) {
                guard name.count <= 1024, String(bytes: name, encoding: .utf8) != nil else { throw P.DecodeError() }
            }
        }
        let names = modelKeys.compactMap { P.text(model, $0) }.map(normalizedModel)
        let timestamp: Int64?
        if step {
            timestamp = try milliseconds(P.nested(data, 8, wanted: timestampFields))
                ?? milliseconds(P.nested(data, 1, wanted: timestampFields))
        } else {
            let wrapper = try P.nested(data, 9, wanted: timeWrapperFields)
            try P.validate(wrapper)
            timestamp = try milliseconds(P.nested(wrapper, 4, wanted: timestampFields))
        }
        let ownModelID = P.number(model, step ? 1 : 3)
        return Metadata(index: index, model: names.first(where: isConcreteModel),
                        modelID: ownModelID != 0 ? ownModelID : primaryModelID,
                        timestampMs: timestamp, usages: usages)
    }

    private static func milliseconds(_ fields: [Int: [AntigravityProtobuf.Value]]) throws -> Int64? {
        try AntigravityProtobuf.validate(fields, numbers: [1, 2], seconds: true)
        guard AntigravityProtobuf.number(fields, 2) < 1_000_000_000 else { throw AntigravityProtobuf.DecodeError() }
        let seconds = AntigravityProtobuf.number(fields, 1)
        guard seconds > 0, seconds < 100_000_000_000 else { return nil }
        return seconds * 1000 + AntigravityProtobuf.number(fields, 2) / 1_000_000
    }

    /// Lowercase, spaces to `-`, a trailing `(x)` to `-x`.
    static func normalizedModel(_ name: String) -> String {
        var value = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasSuffix(")"), let open = value.lastIndex(of: "(") {
            let inner = value[value.index(after: open)..<value.index(before: value.endIndex)]
            value = value[..<open].trimmingCharacters(in: .whitespaces) + "-" + inner
        }
        for prefix in ["models/", "google/"] where value.hasPrefix(prefix) {
            value.removeFirst(prefix.count)
        }
        return value.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: "-")
    }

    static func isConcreteModel(_ model: String) -> Bool {
        guard model.utf8.count <= 128, DashboardSafeLabel.allows(model),
              model.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) })
        else { return false }
        return model.hasPrefix("gemini-") || model.hasPrefix("claude-") || model.hasPrefix("gpt-")
    }

    /// Generations are the model calls; retries are calls of their own. A
    /// step repeats its call's usage, so with generations present a step
    /// counts only through a response id (it then merges into that call); with
    /// no generation rows, steps are the calls. Entries sharing any response
    /// id are ONE call, merged as T3 Code's reader merges them: the larger
    /// count per field, a concrete model name over a placeholder, the earliest
    /// recorded time, and the first entry's key.
    ///
    /// A call's model is the name recorded for THAT call (PR #8 review 1,
    /// finding 2): a retry can run another model than the entry around it,
    /// and its usage then carries its own model id. The entry's name is used
    /// only when the call's model id is absent or equal to the entry's; a
    /// step index alone cannot identify the model of a generation. Otherwise
    /// use the one concrete name this same file records for that id
    /// (two different names for one id: none). Anything else leaves the
    /// call's model unknown, so it stays unpriced: there is no compiled id
    /// table and no borrowing of another call's model.
    static func records(generations: [Metadata], steps: [Metadata]) -> [AntigravityUsageRecord] {
        typealias P = AntigravityProtobuf
        var learned: [Int64: String?] = [:]
        for entry in generations + steps where entry.modelID > 0 {
            guard let name = entry.model, isConcreteModel(name) else { continue }
            if let previous = learned[entry.modelID] {
                if previous != name { learned[entry.modelID] = .some(nil) }
            } else {
                learned[entry.modelID] = .some(name)
            }
        }
        func model(for usageModelID: Int64, entry: Metadata) -> String? {
            if usageModelID == 0 || entry.modelID == usageModelID, let name = entry.model { return name }
            guard usageModelID > 0, let known = learned[usageModelID] else { return nil }
            return known
        }
        var candidates: [AntigravityUsageRecord] = []
        func add(_ entry: Metadata, source: String, keyedOnly: Bool) {
            for (retry, usage) in entry.usages.enumerated() {
                let output = max(P.number(usage, 3), P.number(usage, 9) + P.number(usage, 10))
                let input = P.number(usage, 2), cached = P.number(usage, 5), created = P.number(usage, 4)
                guard input + cached + created + output > 0 else { continue }
                let ids = [11, 12, 7].compactMap { key in P.text(usage, key).map { "r\(key):\($0)" } }
                if keyedOnly, ids.isEmpty { continue }
                let usageModelID = P.number(usage, 1)
                candidates.append(AntigravityUsageRecord(
                    keys: ids.isEmpty ? ["\(source):\(entry.index):\(retry)"] : ids,
                    model: model(for: usageModelID != 0 ? usageModelID : entry.modelID, entry: entry),
                    timestampMs: entry.timestampMs,
                    inputTokens: input, cacheReadTokens: cached, cacheWriteTokens: created,
                    outputTokens: output, reasoningTokens: min(output, P.number(usage, 9))))
            }
        }
        generations.forEach { add($0, source: "g", keyedOnly: false) }
        steps.forEach { add($0, source: "s", keyedOnly: !generations.isEmpty) }

        return candidates
    }

    // MARK: SQLite

    private static func columns(_ db: OpaquePointer) -> [String: Set<String>]? {
        guard let names = textRows(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('gen_metadata','steps','trajectory_meta','trajectory_metadata_blob') AND upper(sql) NOT LIKE 'CREATE VIRTUAL%'", columns: 1) else { return nil }
        var result: [String: Set<String>] = [:]
        for name in names.compactMap({ $0.first ?? nil }) {
            guard let info = textRows(db, sql: "SELECT name FROM pragma_table_info('\(name)')", columns: 1) else { return nil }
            result[name] = Set(info.compactMap { $0.first ?? nil })
        }
        return result
    }

    private static func textRows(_ db: OpaquePointer, sql: String, columns: Int) -> [[String?]]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_stmt_readonly(statement) != 0 else { return nil }
        var rows: [[String?]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return rows }
            guard status == SQLITE_ROW, rows.count < 10_000 else { return nil }
            var row: [String?] = []
            for column in 0..<Int32(columns) {
                if sqlite3_column_type(statement, column) == SQLITE_NULL { row.append(nil); continue }
                guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
                      let data = sqlite3_column_text(statement, column) else { return nil }
                let count = Int(sqlite3_column_bytes(statement, column))
                guard count <= 1024,
                      let text = String(bytes: UnsafeBufferPointer(start: data, count: count), encoding: .utf8),
                      !text.utf8.contains(0) else { return nil }
                row.append(text)
            }
            rows.append(row)
        }
    }

    // Tiny rows and repeated retries can exhaust memory well before the
    // byte cap. Bound both tables and all nested usages together.
    private struct DecodeBudget {
        var bytes = 128 * 1024 * 1024
        var rows = maximumRows
        var usages = maximumRows
    }

    private static func metadataRows(_ db: OpaquePointer, sql: String, step: Bool, budget: inout DecodeBudget,
                                     deadline: ReadOnlySQLiteQuery.Deadline) throws -> [Metadata] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw AntigravityProtobuf.DecodeError()
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_stmt_readonly(statement) != 0 else { throw AntigravityProtobuf.DecodeError() }
        var result: [Metadata] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW, !deadline.expired, budget.rows > 0,
                  sqlite3_column_type(statement, 0) == SQLITE_INTEGER else { throw AntigravityProtobuf.DecodeError() }
            let index = sqlite3_column_int64(statement, 0)
            let type = sqlite3_column_type(statement, 1)
            if type == SQLITE_NULL, step { continue }
            guard type == SQLITE_BLOB, index >= 0, index != result.last?.index else { throw AntigravityProtobuf.DecodeError() }
            let size = Int(sqlite3_column_bytes(statement, 1))
            budget.rows -= 1
            budget.bytes -= size
            guard size <= maximumBlobBytes, budget.bytes >= 0 else { throw AntigravityProtobuf.DecodeError() }
            let blob: [UInt8]
            if size == 0 {
                blob = []
            } else if let pointer = sqlite3_column_blob(statement, 1) {
                blob = Array(UnsafeRawBufferPointer(start: pointer, count: size))
            } else {
                throw AntigravityProtobuf.DecodeError()
            }
            let entry = try metadata(blob, index: index, step: step)
            budget.usages -= entry.usages.count
            guard budget.usages >= 0, !deadline.expired else { throw AntigravityProtobuf.DecodeError() }
            result.append(entry)
        }
    }
}
