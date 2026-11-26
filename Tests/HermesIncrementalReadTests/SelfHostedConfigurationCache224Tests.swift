import XCTest
import VisualizerTestSupport
@testable import ClaudeVisualizerCore

/// #224: `SelfHostedModels.configurations` keeps ONE decoded answer for the
/// exact stored bytes. These tests pin what it may keep (equal bytes only,
/// never nil, oversize or undecodable data) and that concurrent reads while
/// one thread saves always equal a fresh decode of the bytes they read.
final class SelfHostedConfigurationCache224Tests: XCTestCase {
    private typealias Answer = [String: [String: SelfHostedModels.Configuration]]

    private func encoded(_ name: String, _ rate: String, host: String = "node.local") throws -> Data {
        try JSONEncoder().encode([host: ["default": try SelfHostedModels.Configuration(name: name, prices: [rate, "", "", ""])]])
    }

    /// The decode without the cache: what every read must equal.
    private func fresh(_ data: Data?) -> Answer {
        guard let data, data.count <= 2 * 1024 * 1024 else { return [:] }
        return SelfHostedModels.decodeConfigurations(data) ?? [:]
    }

    func testEqualBytesAreKeptAndAnsweredAndAnyOtherBytesDecodeAgain() throws {
        let first = try encoded("First", "1"), second = try encoded("Second", "2")
        XCTAssertEqual(SelfHostedModels.configurations(stored: first), fresh(first))
        XCTAssertEqual(StoredConfigurations.shared.keptData, first, "a decoded value is kept for its bytes")
        // A copy with the same bytes in a different buffer still hits.
        let copy = Data(Array(first))
        XCTAssertEqual(StoredConfigurations.shared.result(for: copy), fresh(first))
        XCTAssertEqual(SelfHostedModels.configurations(stored: copy), fresh(first))
        // One byte different (same length): a miss that decodes the new bytes.
        var changed = Array(first)
        let index = try XCTUnwrap(changed.firstIndex(of: UInt8(ascii: "1")))
        changed[index] = UInt8(ascii: "9")
        XCTAssertNil(StoredConfigurations.shared.result(for: Data(changed)))
        XCTAssertEqual(SelfHostedModels.configurations(stored: Data(changed))["node.local"]?["default"]?.prices, ["9", "", "", ""])
        XCTAssertEqual(SelfHostedModels.configurations(stored: second), fresh(second))
        XCTAssertEqual(StoredConfigurations.shared.keptData, second, "one entry: the newest bytes replace it")
        XCTAssertNil(StoredConfigurations.shared.result(for: first))
    }

    func testFilteredEntriesAreDroppedTheSameWayOnAHit() throws {
        // A public host, unsafe model names and an invalid price are
        // filtered by the decode; a kept answer must be that filtered answer.
        let raw = Data("""
            {"node.local":{"default":{"name":"Kept","prices":["1","","",""]},"bad":{"name":"Bad price","prices":["-1","","",""]}},
             "api.example.com":{"default":{"name":"Public","prices":["1","","",""]}},
             "lab.local":{"":{"name":"Empty model","prices":["1","","",""]},"bell\\u0007model":{"name":"Control","prices":["1","","",""]}}}
            """.utf8)
        let expected: Answer = ["node.local": ["default": try SelfHostedModels.Configuration(name: "Kept", prices: ["1", "", "", ""])]]
        XCTAssertEqual(fresh(raw), expected)
        XCTAssertEqual(SelfHostedModels.configurations(stored: raw), expected, "miss")
        XCTAssertEqual(SelfHostedModels.configurations(stored: raw), expected, "hit")
    }

    func testNilOversizeAndUndecodableDataAnswerEmptyAndAreNeverKept() throws {
        try IsolatedDefaults.with("vz224-bounds") { defaults in
            let valid = try encoded("Valid", "1")
            defaults.set(valid, forKey: SelfHostedModels.defaultsKey)
            XCTAssertEqual(SelfHostedModels.configurations(defaults: defaults), fresh(valid))
            XCTAssertEqual(StoredConfigurations.shared.keptData, valid)

            // Exactly at the bound: valid JSON padded with whitespace decodes and is kept.
            let limit = 2 * 1024 * 1024
            let atLimit = valid + Data(repeating: UInt8(ascii: " "), count: limit - valid.count)
            XCTAssertEqual(atLimit.count, limit)
            defaults.set(atLimit, forKey: SelfHostedModels.defaultsKey)
            XCTAssertEqual(SelfHostedModels.configurations(defaults: defaults), fresh(valid), "the bound itself is allowed, as before")
            XCTAssertEqual(StoredConfigurations.shared.keptData, atLimit)

            let cases: [(String, Data)] = [
                ("one byte over the bound", atLimit + Data(" ".utf8)),
                ("not JSON", Data("not json".utf8)),
                ("JSON of the wrong shape", Data("[1,2,3]".utf8)),
                ("a truncated value", valid.prefix(valid.count - 2)),
            ]
            for (label, data) in cases {
                defaults.set(valid, forKey: SelfHostedModels.defaultsKey)
                XCTAssertEqual(SelfHostedModels.configurations(defaults: defaults), fresh(valid), label)
                defaults.set(data, forKey: SelfHostedModels.defaultsKey)
                XCTAssertEqual(SelfHostedModels.configurations(defaults: defaults), [:], label)
                XCTAssertEqual(SelfHostedModels.configurations(stored: data), [:], label)
                XCTAssertNotEqual(StoredConfigurations.shared.keptData, data, "\(label) is never kept")
                XCTAssertEqual(StoredConfigurations.shared.keptData, valid, "\(label) leaves the entry as it was")
            }
            let oversize = atLimit + Data(" ".utf8)
            StoredConfigurations.shared.keep(fresh(valid), for: oversize)
            XCTAssertEqual(StoredConfigurations.shared.keptData, valid, "keep itself refuses data over the bound")
            defaults.removeObject(forKey: SelfHostedModels.defaultsKey)
            XCTAssertEqual(SelfHostedModels.configurations(defaults: defaults), [:], "no stored value")
            XCTAssertNil(StoredConfigurations.shared.result(for: Data()), "nothing kept answers for empty bytes")
        }
    }

    /// Several threads read while one saves. Every answer equals a fresh
    /// decode of the bytes that thread read, and every answer through the
    /// settings is one of the values actually written.
    func testConcurrentReadsWhileOneThreadSavesAlwaysEqualAFreshDecodeOfTheBytesRead() throws {
        try IsolatedDefaults.with("vz224-stress") { defaults in
            let configurations = try (0..<6).map { try SelfHostedModels.Configuration(name: "Model \($0)", prices: ["\($0 + 1)", "", "", ""]) }
            // Every answer a settings read may give: nothing yet, or one saved configuration.
            let written: [Answer] = [[:]] + configurations.map { ["node.local": ["default": $0]] }
            // Bytes compared directly, including values that must never be kept.
            let pool: [Data] = try (0..<6).map { try encoded("Pool \($0)", "\($0 + 1)") }
                + [Data("garbage".utf8), Data("{}".utf8), try encoded("Other", "4", host: "lab.local")]
            let expected = pool.map(fresh)

            final class Results: @unchecked Sendable {
                let lock = NSLock()
                var failures: [String] = []
                var reads = 0
            }
            let results = Results()
            func fail(_ text: String) {
                results.lock.lock(); if results.failures.count < 20 { results.failures.append(text) }; results.lock.unlock()
            }
            let readers = max(4, min(8, ProcessInfo.processInfo.activeProcessorCount))
            DispatchQueue.concurrentPerform(iterations: readers + 1) { worker in
                if worker == 0 {
                    for round in 0..<300 {
                        if round % 25 == 24 {
                            defaults.set(Data("garbage".utf8), forKey: SelfHostedModels.defaultsKey)
                        }
                        do {
                            try SelfHostedModels.save(configurations[round % configurations.count], host: "node.local",
                                                      detectedModel: "default", defaults: defaults)
                        } catch { fail("save \(round): \(error)") }
                    }
                    return
                }
                var local = 0
                for step in 0..<1_500 {
                    let bytes = defaults.data(forKey: SelfHostedModels.defaultsKey)
                    if SelfHostedModels.configurations(stored: bytes) != fresh(bytes) {
                        fail("reader \(worker) step \(step): answer differs from a fresh decode of the bytes read")
                    }
                    let viaSettings = SelfHostedModels.configurations(defaults: defaults)
                    if !written.contains(viaSettings) {
                        fail("reader \(worker) step \(step): an answer that was never saved")
                    }
                    let index = (worker * 7 + step) % pool.count
                    if SelfHostedModels.configurations(stored: pool[index]) != expected[index] {
                        fail("reader \(worker) step \(step): pool value \(index) answered wrongly")
                    }
                    local += 3
                }
                results.lock.lock(); results.reads += local; results.lock.unlock()
            }
            XCTAssertEqual(results.failures, [])
            XCTAssertEqual(results.reads, readers * 4_500)
            XCTAssertEqual(SelfHostedModels.configurations(defaults: defaults), written[1 + 299 % configurations.count], "the last save wins")
        }
    }
}
