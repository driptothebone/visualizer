@testable import ClaudeVisualizerCore
import Foundation
import XCTest

/// Apple's `COMPRESSION_ZLIB` / `NSData .zlib` is raw DEFLATE; Linux uses
/// system zlib in raw mode (`LinuxZlib`) for the same wire format.
final class RawZlibTests: XCTestCase {
    func testRoundTrip() throws {
        var input = Data()
        for index in 0..<200_000 { input.append(UInt8(truncatingIfNeeded: index &* 31 &+ index / 7)) }
        let compressed = try (input as NSData).compressed(using: .zlib) as Data
        XCTAssertLessThan(compressed.count, input.count)
        XCTAssertEqual(try PeerUsageExchange.inflateForTesting(compressed, limit: input.count), input)
    }

    /// A fixed raw-DEFLATE stream ("hello", fixed Huffman), as every
    /// conforming encoder writes it: no zlib header, no checksum.
    func testDecodesFixedRawDeflateVector() throws {
        let vector = Data([0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00])
        XCTAssertEqual(try PeerUsageExchange.inflateForTesting(vector, limit: 64), Data("hello".utf8))
        let compressed = try (Data("hello".utf8) as NSData).compressed(using: .zlib) as Data
        XCTAssertNotEqual(compressed.prefix(1), Data([0x78]), "raw DEFLATE, never a zlib header")
    }

    func testBoundsAndFailures() throws {
        let compressed = try (Data(repeating: 0x41, count: 10_000) as NSData).compressed(using: .zlib) as Data
        XCTAssertThrowsError(try PeerUsageExchange.inflateForTesting(compressed, limit: 9_999)) { error in
            XCTAssertEqual(error as? PeerUsageExchange.ExchangeError, .tooLarge)
        }
        XCTAssertThrowsError(try PeerUsageExchange.inflateForTesting(Data(), limit: 10)) { error in
            XCTAssertEqual(error as? PeerUsageExchange.ExchangeError, .malformed("empty"))
        }
        XCTAssertThrowsError(try PeerUsageExchange.inflateForTesting(compressed.prefix(compressed.count / 2), limit: 20_000)) { error in
            XCTAssertEqual(error as? PeerUsageExchange.ExchangeError, .malformed("truncated"))
        }
        XCTAssertThrowsError(try PeerUsageExchange.inflateForTesting(Data([0xff, 0xff, 0xff, 0xff]), limit: 64)) { error in
            XCTAssertEqual(error as? PeerUsageExchange.ExchangeError, .malformed("inflate"))
        }
    }

    /// A whole usage document: Linux encode, then decode, keeps every fact.
    func testPeerUsageDocumentRoundTrip() throws {
        let document = try MacFixtureInputs.peerUsageDocument()
        let body = try PeerUsageExchange.encode(document)
        let decoded = try PeerUsageExchange.decode(body)
        XCTAssertEqual(decoded.skippedFacts, 0)
        XCTAssertEqual(decoded.facts.count, 2)
        XCTAssertEqual(decoded.installationID, PeerUsageExchange.pseudonym("installation", "fixture-installation"))
        XCTAssertEqual(decoded.machineID, PeerUsageExchange.pseudonym("machine", "fixture-machine"))
        XCTAssertEqual(decoded.facts.map(\.model), ["fixture-model-alpha", "fixture-model-gamma"])
        // Priced stays priced, unpriced stays unpriced.
        XCTAssertEqual(decoded.facts[0].money.map(\.amount.value), [4_200])
        XCTAssertEqual(decoded.facts[1].money, [])
        XCTAssertEqual(decoded.facts[1].counts.inputTokens, nil, "an unread count stays unread")
        // Equal documents encode to equal bytes (stable ETag).
        XCTAssertEqual(try PeerUsageExchange.encode(document), body)
    }

    /// `peer-usage.bin` made on the Mac by the real `PeerUsageExchange.encode`
    /// decodes on Linux to the same document Linux itself produces.
    func testDecodesMacMadePeerUsage() throws {
        let macBody = try LinuxFixtures.macMadeData("peer-usage.bin")
        let mac = try PeerUsageExchange.decode(macBody)
        let linux = try PeerUsageExchange.decode(try PeerUsageExchange.encode(try MacFixtureInputs.peerUsageDocument()))
        XCTAssertEqual(mac.skippedFacts, 0)
        XCTAssertEqual(mac, linux)
        // The inflated wire JSON is the same document, whatever each
        // system's JSON formatter does with spacing or escapes.
        let macJSON = try LinuxFixtures.jsonObject(try PeerUsageExchange.inflateForTesting(macBody, limit: 1 << 20))
        let linuxJSON = try LinuxFixtures.jsonObject(try PeerUsageExchange.inflateForTesting(
            try PeerUsageExchange.encode(try MacFixtureInputs.peerUsageDocument()), limit: 1 << 20))
        XCTAssertEqual(macJSON, linuxJSON)
    }
}
