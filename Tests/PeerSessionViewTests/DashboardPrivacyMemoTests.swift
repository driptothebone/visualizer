import Foundation
import XCTest
@testable import ClaudeVisualizerCore

/// Canonical policy checks for the bounded, per-scrub verdict memo. These do not
/// use wall-clock assertions or claim installed-app CPU/energy acceptance.
final class DashboardPrivacyMemoTests: XCTestCase {
    private func scrub(_ value: Any, maximum: Int = DashboardPrivacy.defaultValueBudget) throws -> (Any, Int) {
        var visited = 0
        let result = try DashboardPrivacy.scrub(value, budget: &visited, maximum: maximum)
        return (result, visited)
    }

    func testCanonicallyEqualUnicodeValuesKeepDifferentByteDecisions() throws {
        let composed = String(repeating: "é", count: 100)
        let decomposed = String(repeating: "e\u{301}", count: 100)
        XCTAssertEqual(composed, decomposed, "Swift String equality alone is not a valid memo key")
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
        XCTAssertTrue(DashboardPrivacy.allowsValue(composed))
        XCTAssertFalse(DashboardPrivacy.allowsValue(decomposed))
        for values in [[composed, decomposed], [decomposed, composed]] {
            let (result, count) = try scrub(values)
            let output = try XCTUnwrap(result as? [String])
            XCTAssertEqual(count, values.count + 1)
            for (index, input) in values.enumerated() {
                let expected = DashboardPrivacy.allowsValue(input) ? input
                    : DashboardSafeLabel.label(input, dimension: "item")
                XCTAssertEqual(Data(output[index].utf8), Data(expected.utf8))
            }
        }
    }

    func testContextAndDimensionAreNotLostWhenVerdictsRepeat() throws {
        XCTAssertFalse(DashboardPrivacy.allowsValue("working", key: "accountCorrelator"))
        XCTAssertTrue(DashboardPrivacy.allowsValue("working", key: "label"))
        let privateValue = "/fixture/private-model"
        let input: [[String: Any]] = [
            ["dimension": "model", "label": privateValue],
            ["dimension": "session", "label": privateValue]
        ]
        let (safe, _) = try scrub(input)
        let rows = try XCTUnwrap(safe as? [[String: String]])
        XCTAssertEqual(rows[0]["label"], DashboardSafeLabel.label(privateValue, dimension: "model"))
        XCTAssertEqual(rows[1]["label"], DashboardSafeLabel.label(privateValue, dimension: "session"))
        XCTAssertNotEqual(rows[0]["label"], rows[1]["label"], "Memoize verdicts, never transformed labels")
    }

    func testEntryAndPayloadPressureStillChecksEveryValue() throws {
        let manyPairs = (0..<1_000).map { ["label": "unique-value-\($0)", "state": "unique-state-\($0)"] }
        let manyBytes = (0..<1_000).map { ["label": String(repeating: "q", count: 240) + "-\($0)"] }
        for input in [manyPairs, manyBytes] {
            let (output, visited) = try scrub(input)
            XCTAssertEqual(output as? [[String: String]], input)
            XCTAssertEqual(visited, input.reduce(1) { $0 + 1 + $1.count })
        }
        // A value after cap pressure must still be sanitized, not blindly passed.
        let tail: [[String: String]] = manyPairs + [["label": "/fixture/private-tail"]]
        let (output, _) = try scrub(tail)
        let rows = try XCTUnwrap(output as? [[String: String]])
        XCTAssertEqual(rows.last?["label"], DashboardSafeLabel.label("/fixture/private-tail", dimension: "item"))
        XCTAssertNotEqual(rows.last?["label"], "/fixture/private-tail")
    }

    func testRepeatedValuesNeverBypassVisitedBudget() throws {
        let (valid, count) = try scrub(["safe", "safe", "safe"], maximum: 4)
        XCTAssertEqual(valid as? [String], ["safe", "safe", "safe"])
        XCTAssertEqual(count, 4)
        XCTAssertThrowsError(try scrub(["safe", "safe", "safe"], maximum: 3))
        let exact: [Any] = Array(repeating: Array(repeating: 0, count: 1_023), count: 63)
            + [Array(repeating: 0, count: 1_022)]
        let (_, boundaryCount) = try scrub(exact)
        XCTAssertEqual(boundaryCount, DashboardPrivacy.defaultValueBudget)
        let over: [Any] = Array(repeating: Array(repeating: 0, count: 1_023), count: 64)
        XCTAssertThrowsError(try scrub(over))
    }

    func testExistingCollectionDepthAndNumericBoundsRemain() throws {
        XCTAssertNoThrow(try scrub(Array(repeating: "safe", count: 1_100)))
        XCTAssertThrowsError(try scrub(Array(repeating: "safe", count: 1_101)))
        let valid = Dictionary(uniqueKeysWithValues: (0..<256).map { ("field-\($0)", "safe") })
        let invalid = Dictionary(uniqueKeysWithValues: (0..<257).map { ("field-\($0)", "safe") })
        XCTAssertNoThrow(try scrub(valid))
        XCTAssertThrowsError(try scrub(invalid))
        var value: Any = "safe"
        for _ in 0..<32 { value = [value] }
        XCTAssertNoThrow(try scrub(value))
        XCTAssertThrowsError(try scrub([value]))
        XCTAssertThrowsError(try scrub(["value": Double.infinity]))
        XCTAssertThrowsError(try scrub(["value": 1_000_000_000_001.0]))
    }

    func testPublicReportKeepsItsOwnLargerValueBudget() throws {
        let rows = Array(repeating: Array(repeating: 0, count: 1_023), count: 64)
        let document: [String: Any] = ["schemaVersion": 1, "rows": rows]
        XCTAssertThrowsError(try scrub(document), "State's default budget remains bounded")
        let input = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        let output = try XCTUnwrap(DashboardReportDTO.project(input, kind: .usage))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(decoded["rows"] as? [[Int]], rows, "Report byte-derived budget is not replaced by the state budget")
    }

    func testExistingKeyPolicyAndIndependentCallsRemain() throws {
        let raw: [String: Any] = ["limitID": "capacity", "description": "excluded",
            "toolCounts": ["command": 1, "secret": "must disappear"], "label": "safe"]
        for _ in 0..<2 {
            let (output, _) = try scrub(raw)
            let safe = try XCTUnwrap(output as? [String: Any])
            XCTAssertEqual(safe["limitID"] as? String, "capacity")
            XCTAssertNil(safe["description"])
            let counts = try XCTUnwrap(safe["toolCounts"] as? [String: Any])
            XCTAssertEqual((counts["command"] as? NSNumber)?.intValue, 1)
            XCTAssertNil(counts["secret"])
        }
    }
}
