import Foundation
import CoreFoundation

/// dashboard may show bounded human-readable names, profiles and product labels.
/// Keep that exception here; do not weaken the read-only query service's stricter contract.
enum DashboardPrivacy {
    enum ProjectionError: Error { case bounds }
    private static let publicNameWords: Set<String> = ["name", "names", "title", "profile", "hostname", "machinename"]
    private static let forbiddenWords = ReadOnlyQueryPrivacy.forbiddenWords.subtracting(publicNameWords)
    private static let proseFields: Set<String> = ["goalObjective", "backgroundTasks", "description", "objective"]

    static func allowsValue(_ value: String, key: String = "label") -> Bool {
        guard !value.isEmpty, !value.contains("~/"),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              ReadOnlyQueryPrivacy.valueRule(value, key: key, exemptIdentifiers: false) == nil else { return false }
        let lower = value.lowercased()
        let fragments = ReadOnlyPrivacyRules.forbiddenValueFragments + ["ghp_", "xoxb-", "-----BEGIN", "Bearer "]
        return !fragments.contains { lower.contains($0.lowercased()) }
    }

    static func allowsKey(_ key: String) -> Bool {
        guard !proseFields.contains(key) else { return false }
        // A capacity limit's product label is not a session/account identity.
        if key == "limitID" { return true }
        let words = ReadOnlyPrivacyRules.words(ofField: key)
        return !forbiddenWords.contains(key.lowercased()) && !forbiddenWords.contains(words.joined())
            && !words.contains(where: { forbiddenWords.contains($0) })
    }

    /// The value count a state/peer projection may visit.
    static let defaultValueBudget = 65_536

    /// Every JSON value needs at least two bytes (one character plus a comma,
    /// colon or bracket), so a document within `bytes` can never hold more
    /// values than this. A report's value budget follows its OWN byte cap: the
    /// fixed 65,536 refused the owner's 168-day history (~104,000 values in
    /// ~423 KB) and `/api/usage-history` answered 503 while the history kept
    /// growing by ~600 values a day.
    static func valueBudget(forBytes bytes: Int) -> Int { bytes / 2 + 1 }

    /// Cache only deterministic verdicts within this single scrub. Exact UTF-8
    /// matters: canonically equal Swift Strings can differ at the byte limit.
    /// Payload caps exclude dictionary/Data metadata; no cache survives a call.
    private struct VerdictKey: Hashable { let key: Data; let value: Data }
    private struct Memo {
        var values: [VerdictKey: Bool] = [:]
        var bytes = 0
        mutating func allows(_ value: String, key: String = "label") -> Bool {
            let v = value.utf8.count, k = key.utf8.count
            guard v <= 256, k <= 256 else { return DashboardPrivacy.allowsValue(value, key: key) }
            let pair = VerdictKey(key: Data(key.utf8), value: Data(value.utf8))
            if let answer = values[pair] { return answer }
            let answer = DashboardPrivacy.allowsValue(value, key: key)
            if values.count < 1024 && bytes + v + k <= 65536 {
                values[pair] = answer; bytes += v + k
            }
            return answer
        }
    }
    static func scrub(_ value: Any, depth: Int = 0, budget: inout Int, maximum: Int = defaultValueBudget,
                      parent: String = "", dimension: String = "") throws -> Any {
        var memo = Memo()
        return try scrubMemo(value, depth: depth, budget: &budget, maximum: maximum, parent: parent, dimension: dimension, memo: &memo)
    }
    private static func scrubMemo(_ value: Any, depth: Int = 0, budget: inout Int, maximum: Int = defaultValueBudget,
                      parent: String = "", dimension: String = "", memo: inout Memo) throws -> Any {
        budget += 1
        guard budget <= maximum, depth <= 32 else { throw ProjectionError.bounds }
        if value is NSNull { return NSNull() }
        if let text = value as? String {
            // Empty strings are absence, not private prose.
            if text.isEmpty || memo.allows(text, key: parent) { return text }
            return DashboardSafeLabel.label(text, dimension: dimension.isEmpty ? "item" : dimension)
        }
        if let number = value as? NSNumber {
            guard number.doubleValue.isFinite, abs(number.doubleValue) <= 1_000_000_000_000 else { throw ProjectionError.bounds }
            return number
        }
        if let rows = value as? [Any] {
            guard rows.count <= 1_100 else { throw ProjectionError.bounds }
            // Never compact an indexed metric vector or series array.
            return try rows.map { try scrubMemo($0, depth: depth + 1, budget: &budget, maximum: maximum,
                                            parent: parent, dimension: dimension, memo: &memo) }
        }
        if let object = value as? [String: Any] {
            guard object.count <= 256 else { throw ProjectionError.bounds }
            var result: [String: Any] = [:]
            let sectionDimension = (object["dimension"] as? String).flatMap { memo.allows($0) ? $0 : nil } ?? dimension
            for key in object.keys.sorted() {
                guard allowsKey(key) || (parent == "toolCounts" && object[key] is NSNumber) else { continue }
                let safeKey = memo.allows(key) ? key : DashboardSafeLabel.label(key, dimension: "item")
                // A hostile dynamic key must not overwrite a real published field.
                guard result[safeKey] == nil else { throw ProjectionError.bounds }
                result[safeKey] = try scrubMemo(object[key]!, depth: depth + 1, budget: &budget, maximum: maximum,
                                            parent: key, dimension: sectionDimension, memo: &memo)
            }
            return result
        }
        throw ProjectionError.bounds
    }

    static func additionalFields(_ raw: [String: Any], excluding: Set<String>) throws -> [String: DashboardJSONValue] {
        var budget = 0
        let extras = raw.filter { !excluding.contains($0.key) }
        let safe = try scrub(extras, budget: &budget) as! [String: Any]
        return safe.mapValues(DashboardJSONValue.init)
    }
}

/// Small Encodable bridge for bounded, already-scrubbed forward-compatible fields.
struct DashboardJSONKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ value: String) { stringValue = value }
    init?(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { return nil }
}
struct DashboardJSONValue: Encodable {
    let value: Any
    init(_ value: Any) { self.value = value }
    func encode(to encoder: Encoder) throws {
        if let object = value as? [String: Any] {
            var container = encoder.container(keyedBy: DashboardJSONKey.self)
            for key in object.keys.sorted() { try container.encode(DashboardJSONValue(object[key]!), forKey: DashboardJSONKey(key)) }
        } else if let array = value as? [Any] {
            var container = encoder.unkeyedContainer()
            for item in array { try container.encode(DashboardJSONValue(item)) }
        } else {
            var container = encoder.singleValueContainer()
            if value is NSNull { try container.encodeNil() }
            else if let text = value as? String { try container.encode(text) }
            else if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() { try container.encode(number.boolValue) }
                else if ["d", "f"].contains(String(cString: number.objCType)) { try container.encode(number.doubleValue) }
                else { try container.encode(number.int64Value) }
            }
        }
    }
}

/// Forward report fields and numbers, except private keys/values. Unknown safe
/// enums and new producer fields must not silently become zero or unavailable.
public enum DashboardReportDTO {
    public enum Kind { case usage, history }
    public static func project(_ data: Data, kind: Kind) -> Data? {
        let maximum = kind == .usage ? 2 * 1024 * 1024 : 4 * 1024 * 1024
        guard data.count <= maximum, let raw = try? JSONSerialization.jsonObject(with: data),
              let document = raw as? [String: Any],
              (document["schemaVersion"] as? Int) == 1 else { return nil }
        if kind == .history {
            guard document["generator"] as? String == "visualizer.usage-history",
                  document["days"] is [Any], document["dimensions"] is [String: Any] else { return nil }
        }
        var budget = 0
        guard let projected = try? DashboardPrivacy.scrub(document, budget: &budget,
                                                          maximum: DashboardPrivacy.valueBudget(forBytes: maximum)),
              let output = try? JSONSerialization.data(withJSONObject: projected, options: [.sortedKeys]),
              output.count <= maximum else { return nil }
        return output
    }
}
