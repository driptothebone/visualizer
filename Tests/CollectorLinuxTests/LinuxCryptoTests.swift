@testable import ClaudeVisualizerCore
import Crypto
import Foundation
import XCTest

/// SHA-256 and HMAC-SHA256 on Linux (swift-crypto) give CryptoKit's bytes.
final class LinuxCryptoTests: XCTestCase {
    private func sha256(_ message: String) -> String {
        LinuxFixtures.hex(SHA256.hash(data: Data(message.utf8)))
    }

    private func hmac(key: [UInt8], _ message: String) -> String {
        LinuxFixtures.hex(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(key))))
    }

    /// Published vectors (FIPS 180-4 examples, RFC 4231 cases 1, 2 and 6),
    /// which CryptoKit's `SHA256` and `HMAC<SHA256>` reproduce on the Mac.
    func testPublishedVectors() {
        XCTAssertEqual(sha256(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(sha256("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let cases = MacFixtureInputs.hmacCases
        XCTAssertEqual(hmac(key: cases["rfc4231-1"]!.key, cases["rfc4231-1"]!.message),
                       "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
        XCTAssertEqual(hmac(key: cases["rfc4231-2"]!.key, cases["rfc4231-2"]!.message),
                       "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        XCTAssertEqual(hmac(key: cases["rfc4231-6"]!.key, cases["rfc4231-6"]!.message),
                       "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
    }

    /// The same inputs hashed by CryptoKit on the Mac (`mac-made/digests.json`).
    func testEqualsMacMadeCryptoKitOutput() throws {
        let digests = try LinuxFixtures.jsonObject(try LinuxFixtures.macMadeData("digests.json"))
        let macSHA = try XCTUnwrap(digests["sha256"] as? [String: String])
        let macHMAC = try XCTUnwrap(digests["hmacSHA256"] as? [String: String])
        XCTAssertEqual(Set(macSHA.keys), Set(MacFixtureInputs.sha256Messages.keys))
        XCTAssertEqual(Set(macHMAC.keys), Set(MacFixtureInputs.hmacCases.keys))
        for (name, message) in MacFixtureInputs.sha256Messages {
            XCTAssertEqual(sha256(message), macSHA[name], "SHA-256 \(name)")
        }
        for (name, item) in MacFixtureInputs.hmacCases {
            XCTAssertEqual(hmac(key: item.key, item.message), macHMAC[name], "HMAC-SHA256 \(name)")
        }
    }

    /// Core's own hash-based identities (pseudonyms, correlator, machine ID,
    /// fact digest) come out the same on Linux as on the Mac.
    func testCoreDerivationsEqualMacMade() throws {
        let digests = try LinuxFixtures.jsonObject(try LinuxFixtures.macMadeData("digests.json"))
        let mac = try XCTUnwrap(digests["core"] as? [String: String])
        XCTAssertEqual(MacFixtureInputs.coreDerivations(), mac)
    }

    /// The access-key hash is HMAC-SHA256(salt, domain tag + secret).
    func testAccessKeyMacIsHMACSHA256() {
        let salt = Data(0..<16)
        let expected = HMAC<SHA256>.authenticationCode(
            for: Data("visualizer-access-key-v1|fixture-secret".utf8), using: SymmetricKey(data: salt))
        XCTAssertEqual(AccessKeySecret.mac("fixture-secret", salt: salt), Data(expected))
        XCTAssertEqual(LinuxFixtures.hex(AccessKeySecret.mac("fixture-secret", salt: salt)),
                       hmac(key: MacFixtureInputs.hmacCases["access-key-shaped"]!.key,
                            MacFixtureInputs.hmacCases["access-key-shaped"]!.message))
    }
}
