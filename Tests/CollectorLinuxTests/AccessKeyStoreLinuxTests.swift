@testable import ClaudeVisualizerCore
import Foundation
import XCTest

/// The Mac's key list works unchanged on Linux: salted HMAC only, secret
/// shown once, one writer per folder. Every test uses its own temp folder.
final class AccessKeyStoreLinuxTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testCreateAndVerify() throws {
        let store = AccessKeyStore(directory: folder)
        XCTAssertTrue(store.isAvailable)
        XCTAssertFalse(store.hasValidKey(for: .peer), "a fresh folder holds no key")

        let created = try store.create(name: "desk", scopes: [.peer], expiresAt: nil)
        XCTAssertNotNil(AccessKeySecret.canonical(created.secret))
        XCTAssertTrue(store.hasValidKey(for: .peer))
        XCTAssertFalse(store.hasValidKey(for: .dashboard))

        XCTAssertEqual(store.verify(created.secret, scope: .peer).keyName, "desk")
        XCTAssertNotNil(store.verify(created.secret, scope: .peer).identity)
        XCTAssertEqual(store.verify(created.secret, scope: .dashboard), .refused(.wrongScope, name: "desk"))
        XCTAssertEqual(store.verify(nil, scope: .peer), .refused(.missing, name: nil))
        guard let other = AccessKeySecret.generate() else { return XCTFail("no random bytes") }
        XCTAssertEqual(store.verify(other, scope: .peer), .refused(.wrong, name: nil))

        // On disk: a salted HMAC, never the secret; private file and folder.
        store.flush()
        let file = folder.appendingPathComponent(AccessKeyStore.fileName)
        let bytes = try Data(contentsOf: file)
        XCTAssertNil(String(decoding: bytes, as: UTF8.self).range(of: created.secret))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let json = try LinuxFixtures.jsonObject(bytes)
        let record = try XCTUnwrap((json["keys"] as? [[String: Any]])?.first)
        XCTAssertEqual((record["salt"] as? String).flatMap { Data(base64Encoded: $0) }?.count, 16)
        XCTAssertEqual((record["hash"] as? String).flatMap { Data(base64Encoded: $0) }?.count, 32)

        // Revocation closes it.
        try store.revoke(name: "desk")
        XCTAssertEqual(store.verify(created.secret, scope: .peer), .refused(.revoked, name: "desk"))
        XCTAssertFalse(store.hasValidKey(for: .peer))
        store.close()
    }

    func testReopenedStoreVerifiesAndOneWriterOwnsTheList() throws {
        let first = AccessKeyStore(directory: folder)
        let created = try first.create(name: "phone", scopes: [.dashboard, .peer], expiresAt: nil)

        // A second store on the same folder while the first is open reads,
        // but changes nothing and opens no network address (flock).
        let second = AccessKeyStore(directory: folder)
        XCTAssertFalse(second.isAvailable)
        XCTAssertFalse(second.hasValidKey(for: .peer))
        XCTAssertThrowsError(try second.create(name: "other", scopes: [.peer], expiresAt: nil))
        second.close()

        first.close()
        let reopened = AccessKeyStore(directory: folder)
        XCTAssertTrue(reopened.isAvailable)
        XCTAssertEqual(reopened.verify(created.secret, scope: .dashboard).keyName, "phone")
        XCTAssertEqual(reopened.list().map(\.name), ["phone"])
        reopened.close()
    }

    func testSecretsComeFromTheSystemRandomSource() {
        let secrets = (0..<64).compactMap { _ in AccessKeySecret.generate() }
        XCTAssertEqual(secrets.count, 64)
        XCTAssertEqual(Set(secrets).count, 64)
        XCTAssertTrue(secrets.allSatisfy { AccessKeySecret.canonical($0) != nil })
    }
}
