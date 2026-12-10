import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A bounded protobuf field reader for Antigravity's conversation blobs
/// (issue #5). Only varint and length-delimited fields are kept, and only the
/// field numbers asked for; any other wire type, a truncated field or a
/// field number 0 makes the whole blob unreadable (fail closed). Nothing a
/// blob carries besides numbers and the model name ever leaves this file.
public enum AntigravityProtobuf {
    public enum Value: Equatable, Sendable {
        case varint(UInt64)
        case bytes([UInt8])
    }

    public struct DecodeError: Error, Equatable {}

    /// Fields by number, in order. Fixed-width fields (wire 1 and 5) are
    /// skipped; groups (3, 4) and unknown wire types are refused.
    public static func fields(_ bytes: ArraySlice<UInt8>, wanted: Set<Int>) throws -> [Int: [Value]] {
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
            guard number > 0, number <= UInt64(Int32.max) else { throw DecodeError() }
            let field = Int(number)
            switch tag & 7 {
            case 0:
                let value = try varint()
                if wanted.contains(field) { result[field, default: []].append(.varint(value)) }
            case 1, 5:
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

    static func number(_ fields: [Int: [Value]], _ key: Int) -> Int64 {
        guard case .varint(let value)? = fields[key]?.first, value <= UInt64(Int64.max) else { return 0 }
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
public struct AntigravityUsageRecord: Equatable, Sendable {
    /// Stable within the conversation: the first response id the call
    /// carries, else its generation row and retry index.
    public let key: String
    /// The name the same file recorded for the call, normalized; nil when it
    /// recorded none (never looked up from a compiled enum table).
    public let model: String?
    public let timestampMs: Int64?
    public let inputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let outputTokens: Int64
    public let reasoningTokens: Int64

    public var totalTokens: Int64 { inputTokens + cacheReadTokens + cacheWriteTokens + outputTokens }
}

/// One `conversations/<id>.db` file, read without changing it.
public struct AntigravityConversation: Equatable, Sendable {
    public let id: String
    public let records: [AntigravityUsageRecord]
    public var lastActivityMs: Int64? { records.compactMap(\.timestampMs).max() }
}

/// Reads one Antigravity conversation database (`agy`, standalone or under
/// T3 Code's Antigravity profile). The layout comes from T3 Code's open
/// source reader and synthetic fixtures; agy publishes no schema, so every
/// rule here fails closed:
/// - only `gen_metadata(idx, data)`, `steps(idx, metadata)` and, when it
///   exists, `trajectory_meta(trajectory_id, cascade_id)` are selected; any
///   other table or column is ignored;
/// - a missing required table or column, an unknown wire type, an oversized
///   blob or a session id that does not match the file name makes the whole
///   file `unreadable` (its usage is unknown), never partly counted;
/// - the file is opened read-only with `query_only`, never creates `-wal` or
///   `-shm`, and is read immutably only when no WAL or journal exists, with
///   its stamp checked before and after.
public enum AntigravityConversationReader {
    public enum Outcome: Equatable, Sendable {
        case conversation(AntigravityConversation)
        /// A database without conversation tables (agy's summary index).
        case notConversation
        /// Could not be read safely or decoded; usage stays unknown.
        case unreadable
    }

    /// One blob larger than this is refused (T3 pages multi-MB rows).
    public static let maximumBlobBytes = 32 * 1024 * 1024
    /// Rows read per file before the file counts as unreadable.
    public static let maximumRows = 200_000

    public static func read(fileURL: URL) -> Outcome {
        let path = fileURL.path
        guard let id = conversationID(fileName: fileURL.lastPathComponent) else { return .unreadable }
        let before = FileStamp(path)
        switch SQLiteInPlaceRead.layout(path) {
        case .unsafe:
            return .unreadable
        case .walWithoutSidecars:
            // A cleanly closed WAL database: an ordinary read-only open would
            // CREATE `-wal`/`-shm` beside agy's file. Immutable only while the
            // file stays the same and no WAL or journal appears.
            guard let db = SQLiteInPlaceRead.openImmutable(path) else { return .unreadable }
            let outcome = read(db, id: id, immutable: true)
            let after = FileStamp(path)
            guard before != nil, before == after,
                  !exists(path + "-wal"), !exists(path + "-journal") else { return .unreadable }
            return outcome
        case .rollbackJournal, .walWithSidecars:
            guard let db = SQLiteInPlaceRead.open(path) else { return .unreadable }
            let outcome = read(db, id: id, immutable: false)
            guard let before, let after = FileStamp(path), before.sameFile(as: after) else { return .unreadable }
            return outcome
        }
    }

    /// The conversation id is the file's own name: a UUID, lowercase.
    static func conversationID(fileName: String) -> String? {
        guard fileName.hasSuffix(".db") else { return nil }
        let stem = String(fileName.dropLast(3))
        guard let uuid = UUID(uuidString: stem) else { return nil }
        return uuid.uuidString.lowercased()
    }

    private static func read(_ db: OpaquePointer, id: String, immutable: Bool) -> Outcome {
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        let settings = immutable ? "PRAGMA query_only=1; PRAGMA mmap_size=0" : "PRAGMA query_only=1"
        guard sqlite3_exec(db, settings, nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else { return .unreadable }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        guard let tables = columns(db) else { return .unreadable }
        let hasGenerations = tables["gen_metadata"] != nil, hasSteps = tables["steps"] != nil
        guard hasGenerations || hasSteps else { return .notConversation }
        if hasGenerations, tables["gen_metadata"]?.isSuperset(of: ["idx", "data"]) != true { return .unreadable }
        if hasSteps, tables["steps"]?.isSuperset(of: ["idx", "metadata"]) != true { return .unreadable }
        if let meta = tables["trajectory_meta"] {
            // Plain id columns beat protobuf. Present but naming another
            // conversation: the file is not what its name says.
            let idColumns = ["trajectory_id", "cascade_id"].filter(meta.contains)
            guard !idColumns.isEmpty else { return .unreadable }
            let sql = "SELECT " + idColumns.joined(separator: ", ") + " FROM trajectory_meta LIMIT 16"
            guard let rows = textRows(db, sql: sql, columns: idColumns.count) else { return .unreadable }
            let named = Set(rows.flatMap { $0 }.compactMap { $0 }.map { $0.lowercased() })
            if !named.isEmpty, !named.contains(id) { return .unreadable }
        }
        do {
            let generations = hasGenerations
                ? try metadataRows(db, sql: "SELECT idx, data FROM gen_metadata ORDER BY idx", step: false) : []
            let steps = hasSteps
                ? try metadataRows(db, sql: "SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx", step: true) : []
            return .conversation(AntigravityConversation(id: id, records: records(generations: generations, steps: steps)))
        } catch {
            return .unreadable
        }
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
        if !step, P.bytes(root, 1) == nil { throw P.DecodeError() }
        let data = step ? root : try P.nested(root, 1, wanted: generationFields)
        let model = step ? try P.nested(data, 24, wanted: stepModelFields) : data
        var usages: [[Int: [P.Value]]] = []
        if let usage = P.bytes(data, step ? 9 : 4) { usages.append(try P.fields(usage[...], wanted: usageFields)) }
        let primaryModelID = usages.first.map { P.number($0, 1) } ?? 0
        for case .bytes(let retry) in data[step ? 28 : 17] ?? [] {
            let wrapper = try P.fields(retry[...], wanted: retryFields)
            if let usage = P.bytes(wrapper, 2) { usages.append(try P.fields(usage[...], wanted: usageFields)) }
        }
        let names = [P.text(model, step ? 12 : 19), P.text(model, step ? 8 : 21)].compactMap { $0 }.map(normalizedModel)
        let timestamp: Int64?
        if step {
            timestamp = try milliseconds(P.nested(data, 8, wanted: timestampFields))
                ?? milliseconds(P.nested(data, 1, wanted: timestampFields))
        } else {
            timestamp = try milliseconds(P.nested(P.nested(data, 9, wanted: timeWrapperFields), 4, wanted: timestampFields))
        }
        let ownModelID = P.number(model, step ? 1 : 3)
        return Metadata(index: index, model: names.first(where: isConcreteModel) ?? names.first { !$0.hasPrefix("model_") && !$0.hasPrefix("model-") },
                        modelID: ownModelID != 0 ? ownModelID : primaryModelID,
                        timestampMs: timestamp, usages: usages)
    }

    private static func milliseconds(_ fields: [Int: [AntigravityProtobuf.Value]]) -> Int64? {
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
        return value.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: "-")
    }

    static func isConcreteModel(_ model: String) -> Bool {
        model.hasPrefix("gemini-") || model.hasPrefix("claude-") || model.hasPrefix("gpt-")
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
    /// step may use its generation's (same index) name under the same rule;
    /// otherwise the one concrete name this same file records for that id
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
        var generationByIndex: [Int64: Metadata] = [:]
        for generation in generations where generationByIndex[generation.index] == nil {
            generationByIndex[generation.index] = generation
        }
        func model(for usageModelID: Int64, entry: Metadata, step: Bool) -> String? {
            func matches(_ metadata: Metadata) -> Bool { usageModelID == 0 || metadata.modelID == usageModelID }
            if matches(entry), let name = entry.model { return name }
            if step, let generation = generationByIndex[entry.index], matches(generation), let name = generation.model {
                return name
            }
            guard usageModelID > 0, let known = learned[usageModelID] else { return nil }
            return known
        }
        var candidates: [(record: AntigravityUsageRecord, ids: [String])] = []
        func add(_ entry: Metadata, source: String, keyedOnly: Bool) {
            for (retry, usage) in entry.usages.enumerated() {
                let output = max(P.number(usage, 3), P.number(usage, 9) + P.number(usage, 10))
                let input = P.number(usage, 2), cached = P.number(usage, 5), created = P.number(usage, 4)
                guard input + cached + created + output > 0 else { continue }
                let ids = [11, 12, 7].compactMap { key in P.text(usage, key).map { "r\(key):\($0)" } }
                if keyedOnly, ids.isEmpty { continue }
                let usageModelID = P.number(usage, 1)
                candidates.append((AntigravityUsageRecord(
                    key: ids.first ?? "\(source):\(entry.index):\(retry)",
                    model: model(for: usageModelID != 0 ? usageModelID : entry.modelID, entry: entry, step: source == "s"),
                    timestampMs: entry.timestampMs,
                    inputTokens: input, cacheReadTokens: cached, cacheWriteTokens: created,
                    outputTokens: output, reasoningTokens: min(output, P.number(usage, 9))), ids))
            }
        }
        generations.forEach { add($0, source: "g", keyedOnly: false) }
        steps.forEach { add($0, source: "s", keyedOnly: !generations.isEmpty) }

        // Union by shared response id; the lowest index owns the group.
        var parent = Array(candidates.indices)
        func root(_ index: Int) -> Int {
            var node = index
            while parent[node] != node { parent[node] = parent[parent[node]]; node = parent[node] }
            return node
        }
        var owner: [String: Int] = [:]
        for (index, candidate) in candidates.enumerated() {
            for id in candidate.ids {
                if let other = owner[id] {
                    let (a, b) = (root(index), root(other))
                    if a != b { parent[max(a, b)] = min(a, b) }
                } else {
                    owner[id] = index
                }
            }
        }
        var groups: [Int: [AntigravityUsageRecord]] = [:]
        for index in candidates.indices { groups[root(index), default: []].append(candidates[index].record) }
        return groups.keys.sorted().map { first in
            let members = groups[first] ?? []
            let head = members[0]
            let model = members.compactMap(\.model).first(where: isConcreteModel) ?? members.compactMap(\.model).first
            return AntigravityUsageRecord(
                key: head.key, model: model, timestampMs: members.compactMap(\.timestampMs).min(),
                inputTokens: members.map(\.inputTokens).max() ?? 0,
                cacheReadTokens: members.map(\.cacheReadTokens).max() ?? 0,
                cacheWriteTokens: members.map(\.cacheWriteTokens).max() ?? 0,
                outputTokens: members.map(\.outputTokens).max() ?? 0,
                reasoningTokens: members.map(\.reasoningTokens).max() ?? 0)
        }
    }

    // MARK: SQLite

    private static func columns(_ db: OpaquePointer) -> [String: Set<String>]? {
        guard let names = textRows(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'", columns: 1) else { return nil }
        var result: [String: Set<String>] = [:]
        for name in names.compactMap({ $0.first ?? nil }) where ["gen_metadata", "steps", "trajectory_meta"].contains(name) {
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
            rows.append((0..<Int32(columns)).map { column in
                sqlite3_column_type(statement, column) == SQLITE_TEXT
                    ? sqlite3_column_text(statement, column).map { String(cString: $0) } : nil
            })
        }
    }

    private static func metadataRows(_ db: OpaquePointer, sql: String, step: Bool) throws -> [Metadata] {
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
            guard status == SQLITE_ROW, result.count < maximumRows,
                  sqlite3_column_type(statement, 0) == SQLITE_INTEGER else { throw AntigravityProtobuf.DecodeError() }
            let index = sqlite3_column_int64(statement, 0)
            let type = sqlite3_column_type(statement, 1)
            if type == SQLITE_NULL, step { continue }
            guard type == SQLITE_BLOB || type == SQLITE_TEXT else { throw AntigravityProtobuf.DecodeError() }
            let size = Int(sqlite3_column_bytes(statement, 1))
            guard size <= maximumBlobBytes else { throw AntigravityProtobuf.DecodeError() }
            let blob: [UInt8]
            if size == 0 {
                blob = []
            } else if let pointer = sqlite3_column_blob(statement, 1) {
                blob = Array(UnsafeRawBufferPointer(start: pointer, count: size))
            } else {
                throw AntigravityProtobuf.DecodeError()
            }
            result.append(try metadata(blob, index: index, step: step))
        }
    }

    // MARK: File identity

    struct FileStamp: Equatable {
        let device: UInt64, inode: UInt64, size: Int64
        let modified: [Int], changed: [Int]

        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = UInt64(info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modified = [Int(info.st_mtimespec.tv_sec), Int(info.st_mtimespec.tv_nsec)]
            changed = [Int(info.st_ctimespec.tv_sec), Int(info.st_ctimespec.tv_nsec)]
        }

        func sameFile(as other: FileStamp) -> Bool { device == other.device && inode == other.inode }
    }

    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
    }
}
